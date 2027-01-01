// Included by CameraBridge.c: share its USB routines and serial hardware queue.
static float trackingOldSpeeds[2]={0,0};
static int trackingOwned[2]={0,0};
static float trackingAppliedSpeed[2]={0,0};
static int trackingHasTarget=0;
static int32_t trackingTarget[2]={0,0};
static float trackingDirection[2]={0,0};
static float trackingLastLength=0,trackingLastSpeed=0;
static double trackingLastWrite=0;

int pt_release(void){
 int hadTarget=trackingHasTarget;
 int rc=pt_hold();
 if(hadTarget)usleep(180000);
 for(int i=0;i<2;i++)if(trackingOwned[i]){
  // Speed restoration never issues a move, mode change or capture request.
  if(motor(2,i+1,trackingOldSpeeds[i],NULL))rc=-1;
  else {trackingOwned[i]=0;trackingAppliedSpeed[i]=0;}
 }
 return rc;
}
// Open the exact same HID interface once per correction. Every operation
// still uses the original report bytes and matching response validation.
typedef struct {
 IOHIDManagerRef mgr;CFSetRef devices;IOHIDDeviceRef device;
 uint8_t input[32];int scheduled,opened,managerOpened;
 int group,command,axis,got;float value;
} TrackingHID;
static void tracking_reply(void *ctx,IOReturn result,void *sender,IOHIDReportType type,uint32_t reportID,uint8_t *report,CFIndex n){
 TrackingHID *h=ctx;
 if(result!=kIOReturnSuccess||n<9||reportID!=9||report[0]!=9||(report[1]&31)!=h->group||report[2]!=1||report[3]!=h->command)return;
 if(h->group==1&&report[5]>=1&&report[8]<=3){h->value=report[8];h->got=1;}
 if(h->group==3&&n>=17&&report[5]>=9&&report[8]==h->axis){
  memcpy(&h->value,report+(h->command==1?13:9),4);h->got=isfinite(h->value);
 }
}
static void tracking_close(TrackingHID*h){
 if(h->scheduled)IOHIDDeviceUnscheduleFromRunLoop(h->device,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
 if(h->opened)IOHIDDeviceClose(h->device,kIOHIDOptionsTypeNone);
 if(h->devices)CFRelease(h->devices);
 if(h->mgr){if(h->managerOpened)IOHIDManagerClose(h->mgr,kIOHIDOptionsTypeNone);CFRelease(h->mgr);}
 memset(h,0,sizeof(*h));
}
static int tracking_open(TrackingHID*h){
 if(PID!=PID4K)return fail("Software Tracking not verified for this model",0);
 memset(h,0,sizeof(*h));h->mgr=IOHIDManagerCreate(NULL,kIOHIDOptionsTypeNone);
 if(!h->mgr)return fail("Tracking HID manager unavailable",0);
 int vid=VID,pid=PID;CFNumberRef v=CFNumberCreate(NULL,kCFNumberIntType,&vid),p=CFNumberCreate(NULL,kCFNumberIntType,&pid);
 const void*k[]={CFSTR(kIOHIDVendorIDKey),CFSTR(kIOHIDProductIDKey)},*values[]={v,p};
 CFDictionaryRef m=CFDictionaryCreate(NULL,k,values,2,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
 IOHIDManagerSetDeviceMatching(h->mgr,m);CFRelease(m);CFRelease(v);CFRelease(p);
 IOReturn rc=IOHIDManagerOpen(h->mgr,kIOHIDOptionsTypeNone);
 if(rc){tracking_close(h);return fail("Tracking HID unavailable",rc);}
 h->managerOpened=1;h->devices=IOHIDManagerCopyDevices(h->mgr);
 if(!h->devices||CFSetGetCount(h->devices)!=1){tracking_close(h);return fail("Exactly one PIXY HID required",0);}
 CFSetGetValues(h->devices,(const void**)&h->device);
 rc=IOHIDDeviceOpen(h->device,kIOHIDOptionsTypeNone);
 if(rc){tracking_close(h);return fail("Tracking HID open",rc);}
 h->opened=1;
 IOHIDDeviceScheduleWithRunLoop(h->device,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);h->scheduled=1;
 IOHIDDeviceRegisterInputReportCallback(h->device,h->input,sizeof(h->input),tracking_reply,h);
 return 0;
}
static int tracking_query(TrackingHID*h,int group,int cmd,int axis,float speed,float*out){
 h->group=group;h->command=cmd;h->axis=axis;h->got=0;
 uint8_t q[32]={9,(uint8_t)group,1,(uint8_t)cmd};
 if(group==3){q[5]=q[7]=1;q[8]=(uint8_t)axis;if(cmd==2){q[5]=q[7]=5;memcpy(q+9,&speed,4);}}
 IOReturn rc=IOHIDDeviceSetReport(h->device,kIOHIDReportTypeOutput,9,q,sizeof(q));
 if(rc)return fail("Tracking HID report rejected",rc);
 if(group==3&&cmd==2)return 0;
 double deadline=CFAbsoluteTimeGetCurrent()+(group==1?0.65:0.22);
 while(!h->got&&CFAbsoluteTimeGetCurrent()<deadline)CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.025,true);
 if(!h->got)return fail("Tracking HID response unavailable",0);
 *out=h->value;return 0;
}
static int tracking_mode(TrackingHID*h){
 float mode=0;
 return tracking_query(h,1,1,0,0,&mode)?-1:(int)mode;
}
// The scalar speed can slightly exceed five even though neither quantized
// motor axis does. Keep the same conservative per-axis and travel limits.
static int tracking_short_slow(void){
 if(trackingLastLength>2.4f||trackingLastSpeed<3.0f||trackingLastSpeed>5.5f)return 0;
 for(int i=0;i<2;i++)if(trackingDirection[i]!=0&&trackingAppliedSpeed[i]>5.0f)return 0;
 return 1;
}
// Only called after a visible centered subject has remained in Hold.
int pt_finish_settle(void){
 if(!trackingHasTarget)return 0;
 double age=CFAbsoluteTimeGetCurrent()-trackingLastWrite;
 if(tracking_short_slow()&&age>=0.9){
  
  trackingHasTarget=0;return 0;
 }
 return pt_hold();
}
static int pt_hold_impl(int verifySettled){
 if(!trackingHasTarget){return 0;}
 
 trackingHasTarget=0;
 TrackingHID h;if(tracking_open(&h))return -1;
 USB u;int usbOpened=0;int rc=-1;
 int mode=tracking_mode(&h);
 if(mode!=0&&mode!=3){rc=mode<0?-1:0;goto done;}
 // Open USB before pose readback, not in the braking-critical interval.
 if(start(&u))goto done;usbOpened=1;
 float pose[2]={0,0};double stamp[2]={0,0};
 for(int i=0;i<2;i++){
  if(tracking_query(&h,3,1,i+1,0,&pose[i]))goto done;
  stamp[i]=CFAbsoluteTimeGetCurrent();
  
 }
 if(fabsf(pose[0])>150.5f||pose[1]<-52.5f||pose[1]>90.5f)goto done;
 mode=tracking_mode(&h);
 if(mode!=0&&mode!=3){rc=mode<0?-1:0;goto done;}
 // If the finite target has already arrived, do not send a redundant
 // second absolute target which can cause a small visible bounce.
 if(fabsf(pose[0]-trackingTarget[0]/3600.0f)<0.35f&&fabsf(pose[1]-trackingTarget[1]/3600.0f)<0.35f){rc=0;goto done;}
 // A short finite move may settle a fraction of a degree away from
 // its nominal USB endpoint. For a still-visible centered subject only,
 // confirm that both encoders are actually stationary before skipping a
 // redundant stop. A fresh, large or fast move never takes this path.
 if(verifySettled&&tracking_short_slow()&&CFAbsoluteTimeGetCurrent()-trackingLastWrite>=0.9&&
    fabsf(pose[0]-trackingTarget[0]/3600.0f)<=1.0f&&fabsf(pose[1]-trackingTarget[1]/3600.0f)<=1.0f){
  float second[2]={0,0};int stable=1;
  usleep(65000);
  for(int i=0;i<2;i++){
   if(tracking_query(&h,3,1,i+1,0,&second[i])){stable=0;break;}
   if(fabsf(second[i]-pose[i])>0.12f||fabsf(second[i]-trackingTarget[i]/3600.0f)>1.0f)stable=0;
   pose[i]=second[i];stamp[i]=CFAbsoluteTimeGetCurrent();
  }
  mode=tracking_mode(&h);
  if(mode!=0&&mode!=3){rc=mode<0?-1:0;goto done;}
  if(stable){rc=0;goto done;}
  if(fabsf(pose[0])>150.5f||pose[1]<-52.5f||pose[1]>90.5f)goto done;
 }
 // The live encoder positions age while the other axis and mode are
 // queried. Compensate for that bounded delay without extending the
 // previous endpoint or requesting a backwards correction.
 int32_t a[2];double issued=CFAbsoluteTimeGetCurrent();
 for(int i=0;i<2;i++){
  float elapsed=(float)fmax(0,fmin(0.16,issued-stamp[i]+0.025));
  float lead=fminf(1.2f,trackingAppliedSpeed[i]*elapsed);
  int32_t dest=(int32_t)lroundf((pose[i]+trackingDirection[i]*lead)*3600.0f);
  if(trackingDirection[i]>0&&dest>trackingTarget[i])dest=trackingTarget[i];
  if(trackingDirection[i]<0&&dest<trackingTarget[i])dest=trackingTarget[i];
  a[i]=clamp32(dest,i==0?-150*3600:-52*3600,i==0?150*3600:90*3600);
 }
 
 rc=ctrl(&u,0x0d,1,a,8);
 done:
 
 if(usbOpened)finish(&u);tracking_close(&h);return rc;
}
int pt_hold(void){return pt_hold_impl(0);}
int pt_hold_centered(void){return pt_hold_impl(1);}
static int pt_speed(TrackingHID*h,float speed,float pan,float tilt){
 // Smooth, conservative speed curve; quantize small changes to avoid USB chatter.
 if(!isfinite(speed)||speed<2.99f||speed>36.01f)return fail("Invalid tracking speed",0);
 float length=hypotf(pan,tilt);
 if(length<=0.001f)return 0;
 float delta[2]={fabsf(pan),fabsf(tilt)};
 for(int i=0;i<2;i++){
  // Match axis speeds to the vector so diagonal movement is coordinated.
  float axisSpeed=fmaxf(3.0f,fminf(36.0f,roundf(speed*delta[i]/length)));
  if(delta[i]<0.001f&&trackingOwned[i])continue;
  if(!trackingOwned[i]){
   if(tracking_query(h,3,3,i+1,0,&trackingOldSpeeds[i])||trackingOldSpeeds[i]<1||trackingOldSpeeds[i]>240)return -1;
  }
  if(!trackingOwned[i]||fabsf(trackingAppliedSpeed[i]-axisSpeed)>=0.9f){
   if(tracking_query(h,3,2,i+1,axisSpeed,NULL))return -1;
   trackingOwned[i]=1;trackingAppliedSpeed[i]=axisSpeed;
  }
 }
 return 0;
}
int pt_nudge(float panDegrees,float tiltDegrees,float speed) {
 if(!isfinite(panDegrees)||!isfinite(tiltDegrees)||fabsf(panDegrees)>11.26f||fabsf(tiltDegrees)>8.26f)
    return fail("Tracking correction exceeds limit",0);
 TrackingHID h;if(tracking_open(&h))return -1;
 int rc=-1;USB u;int usbOpened=0;
 int mode=tracking_mode(&h);
 if(mode!=0&&mode!=3){fail("Native tracking or Privacy is active",mode);goto done;}
 if(pt_speed(&h,speed,panDegrees,tiltDegrees)){fail("Tracking motor speed unavailable",0);goto done;}
 float pan=0,tilt=0;
 if(tracking_query(&h,3,1,1,0,&pan)){fail("Motor readback unavailable",0);goto done;}
 if(tracking_query(&h,3,1,2,0,&tilt)){fail("Motor readback unavailable",0);goto done;}
 if(fabsf(pan)>150.5f||tilt<-52.5f||tilt>90.5f){fail("Tracking pose out of range",0);goto done;}
 if(start(&u))goto done;usbOpened=1;
 int32_t now[2];
 if(ctrl(&u,0x0d,0x81,now,8))goto done;
 if(now[1]<-52*3600){fail("Camera pose unavailable",0);goto done;}
 int32_t a[2]={clamp32((int32_t)lroundf((pan+panDegrees)*3600.0f),-150*3600,150*3600),clamp32((int32_t)lroundf((tilt+tiltDegrees)*3600.0f),-52*3600,90*3600)};
 // Both hardware mode checks remain, including immediately before motion.
 mode=tracking_mode(&h);if(mode!=0&&mode!=3){fail("Camera mode changed",mode);goto done;}
 rc=ctrl(&u,0x0d,1,a,8);
 if(!rc){
  trackingHasTarget=1;
  trackingLastLength=hypotf(panDegrees,tiltDegrees);
  trackingLastSpeed=speed;trackingLastWrite=CFAbsoluteTimeGetCurrent();
  for(int i=0;i<2;i++){
   float d=i==0?panDegrees:tiltDegrees;
   trackingDirection[i]=d>0.001f?1:d< -0.001f?-1:0;trackingTarget[i]=a[i];
  }
 }
 done:
 if(usbOpened)finish(&u);tracking_close(&h);return rc;
}
