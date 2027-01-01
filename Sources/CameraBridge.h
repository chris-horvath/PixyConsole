#include <stdint.h>
// Select the one supported physical USB camera; -1 means ambiguous, 0 none.
int pc_detect_camera(void);
int pc_selected_pid(void);
typedef struct { int32_t pan,tilt,panMin,panMax,tiltMin,tiltMax; uint16_t zoom,zoomMin,zoomMax; int zoomOK; } PCState;
int pc_read(PCState *s);
int pc_move(int32_t pan,int32_t tilt,int relative);
int pc_zoom_set(int target);
int pc_mode(int requested);
const char *pc_error(void);
int pc_mic(int requested);
// Confirmed red/green LED states; only Standard or Standby.
int pc_mic_led_set(int red, int expectedMode);
// Discrete color: 0 green, 1 red, 2 blue. Native tracking: red/blue only; never Privacy.
int pc_status_led_set(int color, int expectedMode);

int pc_jog_begin(int axis,int direction);
int pc_jog_step(void);
int pc_jog_end(void);

int pc_center_fast(void);

int pc_capture(PCState *s);
int pc_preset(int32_t pan,int32_t tilt,int zoom);

typedef struct { int value,minimum,maximum,step,defaultValue,available,writable; } PCImageControl;
typedef struct { PCImageControl brightness,contrast,antiFlicker,hue,saturation,sharpness,whiteBalance,whiteBalanceAuto; } PCImageState;
int pc_image_read(PCImageState *s);
int pc_image_set(int selector,int value);
int pc_audio_mode(int requested);
int pc_auto_privacy(int requested);
// Native 4K horizontal (1), vertical (2), and read-only auto-rotate (4).
int pc_video_feature(int selector,int requested);

// Validated Software Tracking motor controller. Use only on the hardware queue.
int pt_nudge(float panDegrees,float tiltDegrees,float speed);
int pt_hold(void);
int pt_hold_centered(void);
int pt_finish_settle(void);
int pt_release(void);
