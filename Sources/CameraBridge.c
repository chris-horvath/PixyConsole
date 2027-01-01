#include "CameraBridge.h"
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/IOKitLib.h>
#include <stdatomic.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <math.h>
#define VID 0x328f
#define PID4K 0x00c0
#define PID2K 0x0118
#ifdef PIXY_RESEARCH
static _Atomic int activePID=PID4K;
#else
static _Atomic int activePID=0;
#endif
int pc_selected_pid(void){return atomic_load(&activePID);}
#define PID (pc_selected_pid())
static int numberProperty(io_service_t device, CFStringRef key){
 CFTypeRef value=IORegistryEntryCreateCFProperty(device,key,kCFAllocatorDefault,0);
 int n=-1;
 if(value&&CFGetTypeID(value)==CFNumberGetTypeID())CFNumberGetValue((CFNumberRef)value,kCFNumberIntType,&n);
 if(value)CFRelease(value);return n;
}
// Select exactly one known physical USB camera at the start of an idle poll.
// Do not retarget an outstanding motion/setting operation to a new device.
int pc_detect_camera(void){
 io_iterator_t iter=0;
 if(IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOUSBHostDevice"),&iter)!=KERN_SUCCESS){atomic_store(&activePID,0);return 0;}
 io_service_t dev;int count=0,pid=0;
 while((dev=IOIteratorNext(iter))){
  int v=numberProperty(dev,CFSTR("idVendor")),p=numberProperty(dev,CFSTR("idProduct"));
  if(v==VID&&(p==PID4K||p==PID2K)){count++;pid=p;}
  IOObjectRelease(dev);
 }
 IOObjectRelease(iter);
 int selected=count==1?pid:0;
 // A model change first invalidates the old connection. On the next idle
 // poll the new model may be selected, after the UI has been disconnected.
 int previous=pc_selected_pid();if(previous&&selected!=previous)selected=0;
 atomic_store(&activePID,selected);return count>1?-1:selected;
}
static char err[128];
const char *pc_error(void){return err;}
static int fail(const char *s,int code){snprintf(err,sizeof(err),"%s (%d)",s,code);return -1;}
typedef struct {void *library,*ctx,*dev;uint16_t index,processorIndex;
 int (*init)(void**);void (*exit)(void*);void *(*open)(void*,uint16_t,uint16_t);void (*close)(void*);int (*ctl)(void*,uint8_t,uint8_t,uint16_t,uint16_t,void*,uint16_t,unsigned);} USB;
static void finish(USB *u){if(u->dev)u->close(u->dev);if(u->ctx)u->exit(u->ctx);if(u->library)dlclose(u->library);memset(u,0,sizeof(*u));}
static int start(USB *u){
 memset(u,0,sizeof(*u));
 if(PID!=PID4K&&PID!=PID2K)return fail("Connect exactly one supported PIXY camera",0);
 // The production app carries its own pinned, dynamically linked libusb.
 // Research builds can still use the previously tested local development setup.
 const char *names[]={"@executable_path/../Frameworks/libusb-1.0.0.dylib",
#ifdef PIXY_RESEARCH
 "/Applications/OpenMTP.app/Contents/Resources/bin/arm64/libusb.dylib","/opt/homebrew/lib/libusb-1.0.dylib","/usr/local/lib/libusb-1.0.dylib",
#endif
 NULL};
 for(int i=0;names[i]&&!u->library;i++)u->library=dlopen(names[i],RTLD_NOW|RTLD_LOCAL);
 if(!u->library)return fail("USB library unavailable",0);
 #define SYM(member,name) do{*(void**)(&u->member)=dlsym(u->library,name);if(!u->member){finish(u);return fail("USB library incomplete",0);}}while(0)
 SYM(init,"libusb_init");SYM(exit,"libusb_exit");SYM(open,"libusb_open_device_with_vid_pid");SYM(close,"libusb_close");SYM(ctl,"libusb_control_transfer");
 int rc=u->init(&u->ctx);if(rc<0){finish(u);return fail("USB init",rc);}
 u->dev=u->open(u->ctx,VID,PID);if(!u->dev){finish(u);return fail("PIXY disconnected or USB unavailable",0);}
 unsigned char h[9];
 rc=u->ctl(u->dev,0x80,6,0x0200,0,h,9,1000);if(rc!=9){finish(u);return fail("USB configuration header",rc);}
 unsigned len=h[2]|h[3]<<8;if(len<9||len>8192){finish(u);return fail("USB descriptor length",len);}
 unsigned char b[8192];rc=u->ctl(u->dev,0x80,6,0x0200,0,b,len,1000);
 if(rc!=(int)len){finish(u);return fail("USB descriptors",rc);}
 int vc=-1;
 for(unsigned i=0;i+2<len&&b[i]>=2&&i+b[i]<=len;i+=b[i]){
   unsigned char *p=b+i;
   if(p[1]==4&&p[0]>=9)vc=(p[5]==0x0e&&p[6]==1)?p[2]:-1;
   if(vc>=0&&p[0]>=6&&p[1]==0x24&&p[2]==2&&p[4]==1&&p[5]==2)u->index=(p[3]<<8)|vc;
   if(vc>=0&&p[0]>=8&&p[1]==0x24&&p[2]==5&&vc==(u->index&255))u->processorIndex=(p[3]<<8)|vc;
 }
 if(u->index)return 0;
 finish(u);return fail("Camera terminal not found",0);
}
static int ctrl(USB*u,int sel,int req,void *buf,int n){int rc=u->ctl(u->dev,req&0x80?0xa1:0x21,req,sel<<8,u->index,buf,n,1000);return rc==n?0:fail("UVC control failed",rc);}
static int readState(USB*u,PCState*s){
 memset(s,0,sizeof(*s));int32_t a[2],lo[2],hi[2];
 if(ctrl(u,0x0d,0x81,a,8)||ctrl(u,0x0d,0x82,lo,8)||ctrl(u,0x0d,0x83,hi,8))return -1;
 s->pan=a[0];s->tilt=a[1];s->panMin=lo[0];s->panMax=hi[0];s->tiltMin=lo[1];s->tiltMax=hi[1];
 s->zoomOK=!ctrl(u,0x0b,0x81,&s->zoom,2)&&!ctrl(u,0x0b,0x82,&s->zoomMin,2)&&!ctrl(u,0x0b,0x83,&s->zoomMax,2);
 return 0;
}
int pc_read(PCState*s){USB u;if(start(&u))return -1;int r=readState(&u,s);finish(&u);return r;}
static int32_t clamp32(int32_t x,int32_t lo,int32_t hi){return x<lo?lo:x>hi?hi:x;}
int pc_move(int32_t pan,int32_t tilt,int relative){
 if(PID==PID2K){int mode=pc_mode(-1);if(mode!=0&&mode!=3)return fail("Switch to Standard to move",mode);}
 USB u;PCState s;if(start(&u))return -1;if(readState(&u,&s)){finish(&u);return -1;}
 if(PID==PID2K&&(s.panMin>=s.panMax||s.tiltMin>=s.tiltMax||s.panMin<-155*3600||s.panMax>155*3600||s.tiltMin<-90*3600||s.tiltMax>90*3600||s.pan<s.panMin||s.pan>s.panMax||s.tilt<-52*3600||s.tilt>s.tiltMax)){finish(&u);return fail("Unverified 2K position range",0);}
 int32_t safeTilt=s.tiltMin<-52*3600?-52*3600:s.tiltMin;
 int32_t a[2]={clamp32((relative?s.pan:0)+pan,s.panMin,s.panMax),clamp32((relative?s.tilt:0)+tilt,safeTilt,s.tiltMax)};
 int r=ctrl(&u,0x0d,1,a,8);finish(&u);return r;
}
int pc_zoom_set(int target){
 USB u;PCState s;if(start(&u))return -1;
 if(readState(&u,&s)||!s.zoomOK||s.zoomMin>=s.zoomMax){finish(&u);return fail("Zoom unavailable",0);}
 uint16_t z=(uint16_t)clamp32(target,s.zoomMin,s.zoomMax);
 int r=ctrl(&u,0x0b,1,&z,2);finish(&u);return r;
}
static int imageSelector(int sel){
 switch(sel){case 2:case 3:case 5:case 6:case 7:case 8:case 10:case 11:return 1;default:return 0;}
}
static int imageValue(USB*u,int sel,int req,int *value){
 unsigned char bytes[2]={0};int size=(sel==5||sel==11||req==0x86)?1:2;
 int rc=u->ctl(u->dev,0xa1,req,sel<<8,u->processorIndex,bytes,size,1000);
 if(rc!=size)return fail("Image control read failed",rc);
 uint16_t x=(uint16_t)bytes[0]|((uint16_t)bytes[1]<<8);
 *value=size==2&&(sel==2||sel==6)?(int)(int16_t)x:(int)x;
 return 0;
}
static void imageRead(USB*u,int sel,PCImageControl*c){
 memset(c,0,sizeof(*c));int info=0;
 if(imageValue(u,sel,0x86,&info)||!(info&1)||imageValue(u,sel,0x81,&c->value)||
    imageValue(u,sel,0x82,&c->minimum)||imageValue(u,sel,0x83,&c->maximum)||
    imageValue(u,sel,0x84,&c->step)||imageValue(u,sel,0x87,&c->defaultValue))return;
 if(c->minimum>c->maximum||c->value<c->minimum||c->value>c->maximum||c->step<1)return;
 c->available=1;c->writable=(info&2)!=0 && !(info&4);
}
int pc_image_read(PCImageState*s){
 memset(s,0,sizeof(*s));USB u;if(start(&u))return -1;
 if(!u.processorIndex){finish(&u);return fail("Image processing unit unavailable",0);}
 imageRead(&u,2,&s->brightness);imageRead(&u,3,&s->contrast);imageRead(&u,5,&s->antiFlicker);
 imageRead(&u,6,&s->hue);imageRead(&u,7,&s->saturation);imageRead(&u,8,&s->sharpness);
 imageRead(&u,10,&s->whiteBalance);imageRead(&u,11,&s->whiteBalanceAuto);
 finish(&u);return 0;
}
int pc_image_set(int sel,int value){
 if(!imageSelector(sel))return fail("Invalid image control",sel);
 int mode=pc_mode(-1);if(mode!=0&&mode!=1&&mode!=3)return fail("Turn camera on first",mode);
 USB u;if(start(&u))return -1;
 if(!u.processorIndex){finish(&u);return fail("Image processing unit unavailable",0);}
 PCImageControl c;imageRead(&u,sel,&c);
 if(!c.available||!c.writable||value<c.minimum||value>c.maximum||(value-c.minimum)%c.step){finish(&u);return fail("Image control unavailable or value invalid",sel);}
 if(sel==10){PCImageControl automatic;imageRead(&u,11,&automatic);if(!automatic.available||automatic.value!=0){finish(&u);return fail("Select manual white balance first",0);}}
 unsigned char bytes[2]={(uint8_t)value,(uint8_t)((uint16_t)value>>8)};
 int size=(sel==5||sel==11)?1:2;
 int rc=u.ctl(u.dev,0x21,1,sel<<8,u.processorIndex,bytes,size,1000);
 if(rc!=size){finish(&u);return fail("Image control write rejected",rc);}
 int actual=0;double deadline=CFAbsoluteTimeGetCurrent()+0.6;
 do{
   rc=imageValue(&u,sel,0x81,&actual);
   if(!rc&&actual==value){finish(&u);return 0;}
   usleep(50000);
 }while(CFAbsoluteTimeGetCurrent()<deadline);
 finish(&u);
 if(rc)return -1;
 return fail("Image control differs from requested value",actual);
}
typedef struct{uint8_t data[32];int mode;} HIDReply;
static void reply(void *context,IOReturn result,void *sender,IOHIDReportType type,uint32_t reportID,uint8_t*report,CFIndex n){
 HIDReply*r=context;
 if(result==kIOReturnSuccess&&n>=9&&reportID==9&&report[0]==9&&(report[1]&31)==1&&report[2]==1&&report[3]==1&&report[5]>=1&&report[8]<=3)r->mode=report[8];
}
int pc_mode(int requested){
 if(requested<-1||requested>2)return fail("Invalid mode",requested);
 if(PID!=PID4K&&PID!=PID2K)return fail("No supported PIXY camera",0);
 IOHIDManagerRef mgr=IOHIDManagerCreate(NULL,kIOHIDOptionsTypeNone);
 int vid=VID,pid=PID;CFNumberRef v=CFNumberCreate(NULL,kCFNumberIntType,&vid),p=CFNumberCreate(NULL,kCFNumberIntType,&pid);
 const void *k[]={CFSTR(kIOHIDVendorIDKey),CFSTR(kIOHIDProductIDKey)},*values[]={v,p};CFDictionaryRef m=CFDictionaryCreate(NULL,k,values,2,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
 IOHIDManagerSetDeviceMatching(mgr,m);CFRelease(m);CFRelease(v);CFRelease(p);
 IOReturn rc=IOHIDManagerOpen(mgr,kIOHIDOptionsTypeNone);CFSetRef ds=IOHIDManagerCopyDevices(mgr);int out=-1;IOHIDDeviceRef d=NULL;
 if(rc||!ds||CFSetGetCount(ds)!=1){fail("PIXY HID unavailable",rc);goto cleanup;}
 CFSetGetValues(ds,(const void**)&d);rc=IOHIDDeviceOpen(d,kIOHIDOptionsTypeNone);if(rc){fail("HID open",rc);goto cleanup;}
 HIDReply r={.mode=-1};IOHIDDeviceScheduleWithRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
 IOHIDDeviceRegisterInputReportCallback(d,r.data,sizeof(r.data),reply,&r);
 if(requested>=0){uint8_t set[32]={9,1,1,0,0,1,0,1,(uint8_t)requested};rc=IOHIDDeviceSetReport(d,kIOHIDReportTypeOutput,9,set,sizeof(set));if(rc){fail("Mode write rejected",rc);goto unschedule;}usleep(200000);}
 uint8_t q[32]={9,1,1,1};rc=IOHIDDeviceSetReport(d,kIOHIDReportTypeOutput,9,q,sizeof(q));
 if(rc){fail("Mode query rejected",rc);goto unschedule;}
 double deadline=CFAbsoluteTimeGetCurrent()+0.65;
 while(r.mode<0 && CFAbsoluteTimeGetCurrent()<deadline)CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.025,true);
 out=r.mode;if(out<0)fail("No mode response",0);
 unschedule: IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);IOHIDDeviceClose(d,kIOHIDOptionsTypeNone);
 cleanup: if(ds)CFRelease(ds);IOHIDManagerClose(mgr,kIOHIDOptionsTypeNone);CFRelease(mgr);return out;
}

// Wired PIXY 4K: the firmware exposes a discrete LED report. Only the
// owner-verified discrete colors; native Tracking accepts only red/blue in the local trial. Never write in Privacy.
typedef struct { uint8_t input[32]; int acknowledged; } MicLEDReply;
static void micLEDReply(void *context,IOReturn result,void *sender,IOHIDReportType type,uint32_t reportID,uint8_t *report,CFIndex n){
 MicLEDReply*r=context;
 if(result==kIOReturnSuccess&&reportID==9&&n>=9&&report[0]==9&&(report[1]&31)==2&&report[2]==2&&report[3]==0&&report[5]==1&&report[7]==1&&report[8]==0x20)r->acknowledged=1;
}
int pc_status_led_set(int color,int expectedMode){
 if(PID!=PID4K)return fail("Custom status LED not verified for this model",0);
 if(color<0||color>2||(expectedMode!=0&&expectedMode!=3&&!(expectedMode==1&&color!=0)))return fail("Invalid status LED state",expectedMode);
 if(pc_mode(-1)!=expectedMode)return fail("Camera mode changed; LED skipped",0);
 IOHIDManagerRef mgr=IOHIDManagerCreate(NULL,kIOHIDOptionsTypeNone);
 int vid=VID,pid=PID;CFNumberRef v=CFNumberCreate(NULL,kCFNumberIntType,&vid),p=CFNumberCreate(NULL,kCFNumberIntType,&pid);
 const void*k[]={CFSTR(kIOHIDVendorIDKey),CFSTR(kIOHIDProductIDKey)},*values[]={v,p};CFDictionaryRef m=CFDictionaryCreate(NULL,k,values,2,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
 IOHIDManagerSetDeviceMatching(mgr,m);CFRelease(m);CFRelease(v);CFRelease(p);
 IOReturn rc=IOHIDManagerOpen(mgr,kIOHIDOptionsTypeNone);CFSetRef ds=IOHIDManagerCopyDevices(mgr);IOHIDDeviceRef d=NULL;int out=-1;
 if(rc||!ds||CFSetGetCount(ds)!=1){fail("PIXY LED unavailable",rc);goto cleanup;}
 CFSetGetValues(ds,(const void**)&d);rc=IOHIDDeviceOpen(d,kIOHIDOptionsTypeNone);if(rc){fail("LED HID open",rc);goto cleanup;}
 MicLEDReply r={0};IOHIDDeviceScheduleWithRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
 IOHIDDeviceRegisterInputReportCallback(d,r.input,sizeof(r.input),micLEDReply,&r);
 uint8_t q[32]={9,2,2,0,0,4,0,4,0,(uint8_t)(color==1),(uint8_t)(color==0),(uint8_t)(color==2)};
 rc=IOHIDDeviceSetReport(d,kIOHIDReportTypeOutput,9,q,sizeof(q));
 if(rc){fail("Microphone LED write rejected",rc);goto unschedule;}
 double deadline=CFAbsoluteTimeGetCurrent()+0.65;
 while(!r.acknowledged&&CFAbsoluteTimeGetCurrent()<deadline)CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.025,true);
 if(r.acknowledged)out=0;else fail("No microphone LED acknowledgement",0);
 unschedule: IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);IOHIDDeviceClose(d,kIOHIDOptionsTypeNone);
 cleanup: if(ds)CFRelease(ds);IOHIDManagerClose(mgr,kIOHIDOptionsTypeNone);CFRelease(mgr);return out;
}


int pc_mic_led_set(int red,int expectedMode){return (red==0||red==1)?pc_status_led_set(red,expectedMode):fail("Invalid microphone LED state",red);}

typedef struct{uint8_t input[32];int group,category,command,length,got;uint32_t value;} SettingReply;
static void settingReply(void*context,IOReturn result,void*sender,IOHIDReportType type,uint32_t reportID,uint8_t*report,CFIndex n){
 SettingReply*r=context;
 if(result!=kIOReturnSuccess||reportID!=9||n<8+r->length||report[0]!=9||(report[1]&31)!=r->group||report[2]!=r->category||report[3]!=r->command||report[5]!=r->length||report[7]!=r->length)return;
 r->value=0;for(int i=0;i<r->length;i++)r->value|=(uint32_t)report[8+i]<<(8*i);r->got=1;
}
static int validSetting(int group,uint32_t value){
 if(group==5)return value>=1&&value<=3;
 if(group==2)return value==0||value==10||value==60||value==900;
 return 0;
}
static int deviceSetting(int group,int category,int setCmd,int getCmd,int length,int requested){
 if(requested<-1||(requested>=0&&!validSetting(group,(uint32_t)requested)))return fail("Invalid camera setting",requested);
 if(PID!=PID4K&&PID!=PID2K)return fail("No supported PIXY camera",0);
 if(requested>=0){int mode=pc_mode(-1);if(mode!=0&&mode!=1&&mode!=3)return fail("Turn camera on first",mode);}
 IOHIDManagerRef mgr=IOHIDManagerCreate(NULL,kIOHIDOptionsTypeNone);
 int vid=VID,pid=PID;CFNumberRef v=CFNumberCreate(NULL,kCFNumberIntType,&vid),p=CFNumberCreate(NULL,kCFNumberIntType,&pid);
 const void*k[]={CFSTR(kIOHIDVendorIDKey),CFSTR(kIOHIDProductIDKey)},*vals[]={v,p};CFDictionaryRef m=CFDictionaryCreate(NULL,k,vals,2,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
 IOHIDManagerSetDeviceMatching(mgr,m);CFRelease(m);CFRelease(v);CFRelease(p);
 IOReturn rc=IOHIDManagerOpen(mgr,kIOHIDOptionsTypeNone);CFSetRef ds=IOHIDManagerCopyDevices(mgr);IOHIDDeviceRef d=NULL;int out=-1;
 if(rc||!ds||CFSetGetCount(ds)!=1){fail("PIXY setting unavailable",rc);goto cleanup;}
 CFSetGetValues(ds,(const void**)&d);rc=IOHIDDeviceOpen(d,kIOHIDOptionsTypeNone);if(rc){fail("HID open",rc);goto cleanup;}
 SettingReply r={.group=group,.category=category,.command=getCmd,.length=length};
 IOHIDDeviceScheduleWithRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
 IOHIDDeviceRegisterInputReportCallback(d,r.input,sizeof(r.input),settingReply,&r);
 if(requested>=0){
   uint8_t set[32]={9,(uint8_t)group,(uint8_t)category,(uint8_t)setCmd,0,(uint8_t)length,0,(uint8_t)length};
   for(int i=0;i<length;i++)set[8+i]=((uint32_t)requested>>(8*i))&255;
   rc=IOHIDDeviceSetReport(d,kIOHIDReportTypeOutput,9,set,sizeof(set));
   if(rc){fail("Setting write rejected",rc);goto unschedule;}
   usleep(200000);
 }
 uint8_t q[32]={9,(uint8_t)group,(uint8_t)category,(uint8_t)getCmd};
 rc=IOHIDDeviceSetReport(d,kIOHIDReportTypeOutput,9,q,sizeof(q));
 if(rc){fail("Setting query rejected",rc);goto unschedule;}
 double deadline=CFAbsoluteTimeGetCurrent()+0.65;
 while(!r.got&&CFAbsoluteTimeGetCurrent()<deadline)CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.025,true);
 if(r.got&&validSetting(group,r.value))out=(int)r.value;else fail("No valid camera setting response",0);
 unschedule: IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);IOHIDDeviceClose(d,kIOHIDOptionsTypeNone);
 cleanup: if(ds)CFRelease(ds);IOHIDManagerClose(mgr,kIOHIDOptionsTypeNone);CFRelease(mgr);return out;
}
int pc_audio_mode(int requested){return deviceSetting(5,0,3,4,1,requested);}
int pc_auto_privacy(int requested){return deviceSetting(2,1,0,1,4,requested);}

// Native firmware image flips, verified on the wired 4K's actual video feed.
// Selector 4 (upside-down correction) is read-only here: its behavior has not
// yet been visually verified. No virtual camera and no unverified selectors.
typedef struct { uint8_t input[32]; int selector,value; } VideoFeatureReply;
static void videoFeatureReply(void*ctx,IOReturn result,void*sender,IOHIDReportType type,uint32_t reportID,uint8_t*report,CFIndex n){
 VideoFeatureReply*r=ctx;
 if(result==kIOReturnSuccess&&reportID==9&&n>=10&&report[0]==9&&(report[1]&31)==4&&report[2]==0&&report[3]==7&&report[5]==2&&report[7]==2&&report[8]==r->selector&&report[9]<=1)r->value=report[9];
}
int pc_video_feature(int selector,int requested){
 if(PID!=PID4K||(selector!=1&&selector!=2&&selector!=4)||requested < -1||requested>1||(selector==4&&requested!=-1))return fail("Video feature unavailable",selector);
 if(requested>=0){int mode=pc_mode(-1);if(mode!=0&&mode!=3)return fail("Switch to Standard to flip video",mode);}
 IOHIDManagerRef mgr=IOHIDManagerCreate(NULL,kIOHIDOptionsTypeNone);
 if(!mgr)return fail("HID manager unavailable",0);
 int vid=VID,pid=PID;CFNumberRef v=CFNumberCreate(NULL,kCFNumberIntType,&vid),p=CFNumberCreate(NULL,kCFNumberIntType,&pid);
 const void*k[]={CFSTR(kIOHIDVendorIDKey),CFSTR(kIOHIDProductIDKey)},*vals[]={v,p};CFDictionaryRef m=CFDictionaryCreate(NULL,k,vals,2,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
 IOHIDManagerSetDeviceMatching(mgr,m);CFRelease(m);CFRelease(v);CFRelease(p);
 IOReturn rc=IOHIDManagerOpen(mgr,kIOHIDOptionsTypeNone);CFSetRef ds=IOHIDManagerCopyDevices(mgr);IOHIDDeviceRef d=NULL;int out=-1;
 if(rc||!ds||CFSetGetCount(ds)!=1){fail("PIXY video feature unavailable",rc);goto cleanup;}
 CFSetGetValues(ds,(const void**)&d);rc=IOHIDDeviceOpen(d,kIOHIDOptionsTypeNone);if(rc){fail("HID open",rc);goto cleanup;}
 VideoFeatureReply r={.selector=selector,.value=-1};
 IOHIDDeviceScheduleWithRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
 IOHIDDeviceRegisterInputReportCallback(d,r.input,sizeof(r.input),videoFeatureReply,&r);
 if(requested>=0){
  uint8_t set[32]={9,4,0,8,0,2,0,2,(uint8_t)selector,(uint8_t)requested};
  rc=IOHIDDeviceSetReport(d,kIOHIDReportTypeOutput,9,set,sizeof(set));
  if(rc){fail("Video flip rejected",rc);goto unschedule;}
  usleep(220000);
 }
 uint8_t q[32]={9,4,0,7,0,1,0,1,(uint8_t)selector};
 rc=IOHIDDeviceSetReport(d,kIOHIDReportTypeOutput,9,q,sizeof(q));
 if(rc){fail("Video feature query rejected",rc);goto unschedule;}
 double deadline=CFAbsoluteTimeGetCurrent()+0.65;
 while(r.value<0&&CFAbsoluteTimeGetCurrent()<deadline)CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.025,true);
 out=r.value;if(out<0)fail("Video feature not confirmed",0);
 unschedule: IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);IOHIDDeviceClose(d,kIOHIDOptionsTypeNone);
 cleanup: if(ds)CFRelease(ds);IOHIDManagerClose(mgr,kIOHIDOptionsTypeNone);CFRelease(mgr);return out;
}

typedef struct { uint8_t input[32]; int cmd,axis,got; float value; } MotorReply;
static void motorReply(void *ctx,IOReturn result,void *sender,IOHIDReportType type,uint32_t reportID,uint8_t *report,CFIndex n){
 MotorReply *r=ctx;
 if(result==kIOReturnSuccess && n>=17 && reportID==9 && report[0]==9 && (report[1]&31)==3 && report[2]==1 && report[3]==r->cmd && report[5]>=9 && report[8]==r->axis){
  memcpy(&r->value,report+(r->cmd==1?13:9),4);r->got=isfinite(r->value);
 }
}
static int motor(int command,int axis,float speed,float *value){
 if(PID!=PID4K)return fail("Custom motor speed not verified for this model",0);
 IOHIDManagerRef mgr=IOHIDManagerCreate(NULL,kIOHIDOptionsTypeNone);
 int vid=VID,pid=PID; CFNumberRef v=CFNumberCreate(NULL,kCFNumberIntType,&vid),p=CFNumberCreate(NULL,kCFNumberIntType,&pid);
 const void *keys[]={CFSTR(kIOHIDVendorIDKey),CFSTR(kIOHIDProductIDKey)},*vals[]={v,p};
 CFDictionaryRef m=CFDictionaryCreate(NULL,keys,vals,2,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
 IOHIDManagerSetDeviceMatching(mgr,m);CFRelease(m);CFRelease(v);CFRelease(p);
 IOReturn rc=IOHIDManagerOpen(mgr,kIOHIDOptionsTypeNone);CFSetRef ds=IOHIDManagerCopyDevices(mgr);IOHIDDeviceRef d=NULL;int out=-1;
 if(rc||!ds||CFSetGetCount(ds)!=1){fail("PIXY motor HID unavailable",rc);goto cleanup;}
 CFSetGetValues(ds,(const void**)&d);rc=IOHIDDeviceOpen(d,kIOHIDOptionsTypeNone);if(rc){fail("Motor HID open",rc);goto cleanup;}
 MotorReply r={.cmd=command,.axis=axis};
 IOHIDDeviceScheduleWithRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
 IOHIDDeviceRegisterInputReportCallback(d,r.input,sizeof(r.input),motorReply,&r);
 uint8_t q[32]={9,3,1,(uint8_t)command,0,1,0,1,(uint8_t)axis};
 if(command==2){q[5]=q[7]=5;memcpy(q+9,&speed,4);}
 rc=IOHIDDeviceSetReport(d,kIOHIDReportTypeOutput,9,q,sizeof(q));
 if(rc){fail("Motor command rejected",rc);goto unschedule;}
 if(command==2){out=0;goto unschedule;}
 double deadline=CFAbsoluteTimeGetCurrent()+0.22;
 while(!r.got && CFAbsoluteTimeGetCurrent()<deadline){CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.025,true);}
 if(r.got){*value=r.value;out=0;}else fail("Motor state unavailable",0);
 unschedule: IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);IOHIDDeviceClose(d,kIOHIDOptionsTypeNone);
 cleanup: if(ds)CFRelease(ds);IOHIDManagerClose(mgr,kIOHIDOptionsTypeNone);CFRelease(mgr);return out;
}
static int jogAxis=0,jogDirection=0,jogHasTarget=0;
static int32_t jogLastTarget=0;
static float oldSpeed=60;
static int jogTarget(float lead){
 float actual=0;if(!jogAxis||motor(1,jogAxis,0,&actual))return -1;
 if(fabsf(actual)>155)return fail("Unexpected motor position",0);
 USB u;PCState s;if(start(&u))return -1;int32_t pos[2];if(ctrl(&u,0x0d,0x81,pos,8)){finish(&u);return -1;}
 s.pan=pos[0];s.tilt=pos[1];s.panMin=-150*3600;s.panMax=150*3600;s.tiltMin=-52*3600;s.tiltMax=90*3600;
 if(s.tilt < -53*3600){finish(&u);return fail("Camera is in privacy position",0);}
 int32_t a[2]={s.pan,s.tilt};int32_t dest=(int32_t)lroundf((actual+jogDirection*lead)*3600.0f);
 // The release target may shorten the outstanding move, but never extend it.
 // A small forward lead accounts for the motor report/USB latency and coast.
 if(lead<5.0f && jogHasTarget){
  if(jogDirection>0 && dest>jogLastTarget)dest=jogLastTarget;
  if(jogDirection<0 && dest<jogLastTarget)dest=jogLastTarget;
 }
 if(jogAxis==1)a[0]=clamp32(dest,s.panMin,s.panMax);
 else a[1]=clamp32(dest,s.tiltMin<-52*3600?-52*3600:s.tiltMin,s.tiltMax);
 int rc=ctrl(&u,0x0d,1,a,8);
 if(!rc){jogLastTarget=a[jogAxis-1];jogHasTarget=1;}
 finish(&u);return rc;
}
int pc_jog_end(void){
 if(!jogAxis)return 0;
 if(PID==PID2K){jogAxis=0;jogDirection=0;jogHasTarget=0;return 0;}
 int a=jogAxis;float speed=oldSpeed;
 int rc=jogHasTarget ? jogTarget(2.0f) : 0;
 // Hold the jog speed during the brief settling interval; restoring it
 // immediately makes the firmware correct a stale target slowly backwards.
 if(!rc && jogHasTarget)usleep(180000);
 if(rc)usleep(250000); // A bounded 5 degree target is the maximum remaining movement.
 jogAxis=0;jogDirection=0;jogHasTarget=0;
 int restore=motor(2,a,speed,NULL);
 return rc||restore?-1:0;
}
int pc_jog_begin(int axis,int direction){
 if((axis!=1&&axis!=2)||(direction!=1&&direction!=-1))return fail("Invalid jog",0);
 if(jogAxis)pc_jog_end();
 int mode=pc_mode(-1);if(mode!=0&&mode!=3)return fail("Switch to Standard to move",mode);
 // The experimental 2K uses small, finite UVC moves at the firmware speed.
 if(PID==PID2K){jogAxis=axis;jogDirection=direction;jogHasTarget=0;int rc=pc_jog_step();if(rc)pc_jog_end();return rc;}
 float speed=0;if(motor(3,axis,0,&speed)||speed<1||speed>240)return fail("Motor speed unavailable",0);
 if(motor(2,axis,60,NULL))return -1;
 oldSpeed=speed;jogAxis=axis;jogDirection=direction;jogHasTarget=0;
 if(jogTarget(5.0f)){pc_jog_end();return fail("Jog could not start",0);}return 0;
}
int pc_jog_step(void){
 if(PID==PID2K){if(!jogAxis)return fail("No active jog",0);return pc_move(jogAxis==1?jogDirection*3600:0,jogAxis==2?jogDirection*3600:0,1);}
 return jogTarget(5.0f);
}
static int positionFast(int32_t targetPan,int32_t targetTilt){
 if(jogAxis)pc_jog_end();
 int cameraMode=pc_mode(-1);if(cameraMode!=0&&cameraMode!=3)return fail("Switch to Standard to center",cameraMode);
 if(PID==PID2K)return pc_move(targetPan,targetTilt,0);
 float speed[2]={0,0};int changed[2]={0,0};int rc=-1;
 for(int i=0;i<2;i++){
  if(motor(3,i+1,0,&speed[i])||speed[i]<1||speed[i]>240)goto restore;
  if(motor(2,i+1,100,NULL))goto restore;
  changed[i]=1;
 }
 rc=pc_move(targetPan,targetTilt,0);
 if(!rc){
  double deadline=CFAbsoluteTimeGetCurrent()+3.5;
  float pan=0,tilt=0;
  int arrived=0;
  while(CFAbsoluteTimeGetCurrent()<deadline){
   if(motor(1,1,0,&pan)||motor(1,2,0,&tilt)){usleep(150000);continue;}
   if(fabsf(pan-targetPan/3600.0f)<1.0f&&fabsf(tilt-targetTilt/3600.0f)<1.0f){arrived=1;break;}
   usleep(65000);
  }
  if(!arrived)rc=fail("Position not confirmed before timeout",0);
 }
 restore:
 for(int i=0;i<2;i++)if(changed[i]&&motor(2,i+1,speed[i],NULL))rc=-1;
 return rc;
}



int pc_center_fast(void){return positionFast(0,0);}
int pc_capture(PCState *s){
 int mode=pc_mode(-1);if(mode!=0&&mode!=3)return fail("Switch to Standard to save a preset",mode);
 if(pc_read(s))return -1;
 if(PID==PID2K)return 0;
 float pan=0,tilt=0;
 if(motor(1,1,0,&pan)||motor(1,2,0,&tilt))return -1;
 if(fabsf(pan)>150.5f||tilt<-52.5f||tilt>90.5f)return fail("Position out of range",0);
 s->pan=clamp32((int32_t)lroundf(pan*3600),s->panMin,s->panMax);
 s->tilt=clamp32((int32_t)lroundf(tilt*3600),-52*3600,s->tiltMax);
 return 0;
}
int pc_preset(int32_t pan,int32_t tilt,int zoom){
 if(pan < -150*3600 || pan > 150*3600 || tilt < -52*3600 || tilt > 90*3600)return fail("Preset out of range",0);
 if(positionFast(pan,tilt))return -1;
 if(zoom<0)return 0;
 USB u;PCState s;if(start(&u))return -1;
 if(readState(&u,&s)||!s.zoomOK){finish(&u);return fail("Preset zoom unavailable",0);}
 uint16_t z=(uint16_t)clamp32(zoom,s.zoomMin,s.zoomMax);
 int rc=ctrl(&u,0x0b,1,&z,2);finish(&u);return rc;
}
#include <CoreAudio/CoreAudio.h>
int pc_mic(int requested){
 int pid=PID;if(pid!=PID4K&&pid!=PID2K)return -1;
 AudioObjectPropertyAddress addr={kAudioHardwarePropertyDevices,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
 UInt32 size=0;
 if(AudioObjectGetPropertyDataSize(kAudioObjectSystemObject,&addr,0,NULL,&size)||size==0||size>65536)return -1;
 AudioDeviceID devices[size/sizeof(AudioDeviceID)];
 if(AudioObjectGetPropertyData(kAudioObjectSystemObject,&addr,0,NULL,&size,devices))return -1;
 AudioDeviceID candidate=0;
 for(unsigned i=0;i<size/sizeof(AudioDeviceID);i++){
  AudioDeviceID d=devices[i];CFStringRef name=NULL;UInt32 n=sizeof(name);
  AudioObjectPropertyAddress nameAddr={kAudioObjectPropertyName,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
  if(AudioObjectGetPropertyData(d,&nameAddr,0,NULL,&n,&name)||!name)continue;
  Boolean match=CFStringFind(name,CFSTR("EMEET PIXY"),kCFCompareCaseInsensitive).location!=kCFNotFound;CFRelease(name);if(!match)continue;
  CFStringRef uid=NULL;n=sizeof(uid);
  AudioObjectPropertyAddress modelAddr={kAudioDevicePropertyModelUID,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
  if(AudioObjectGetPropertyData(d,&modelAddr,0,NULL,&n,&uid)||!uid)continue;
  CFStringRef suffix=CFStringCreateWithFormat(NULL,NULL,CFSTR(":328F:%04X"),pid);
  Boolean modelMatches=CFStringFind(uid,suffix,kCFCompareCaseInsensitive|kCFCompareBackwards|kCFCompareAnchored).location!=kCFNotFound;
  CFRelease(suffix);CFRelease(uid);if(!modelMatches)continue;
  AudioObjectPropertyAddress mute={kAudioDevicePropertyMute,kAudioDevicePropertyScopeInput,kAudioObjectPropertyElementMain};
  if(!AudioObjectHasProperty(d,&mute))continue;
  Boolean settable=0;if(AudioObjectIsPropertySettable(d,&mute,&settable)||!settable)continue;
  if(candidate)return -1; // Never guess between two input devices.
  candidate=d;
 }
 if(!candidate)return -1;
 AudioObjectPropertyAddress mute={kAudioDevicePropertyMute,kAudioDevicePropertyScopeInput,kAudioObjectPropertyElementMain};
 UInt32 value=0,n=sizeof(value);
 if(requested>=0){value=requested?1:0;if(AudioObjectSetPropertyData(candidate,&mute,0,NULL,sizeof(value),&value))return -1;}
 return AudioObjectGetPropertyData(candidate,&mute,0,NULL,&n,&value)?-1:(value?1:0);
}

#include "TrackingMotor.inc"
