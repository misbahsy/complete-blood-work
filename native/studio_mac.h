#ifndef CBW_STUDIO_MAC_H
#define CBW_STUDIO_MAC_H

#include <stdint.h>

// Draws, plays and exports a recording. Blood decides everything about how it looks and moves; this draws it.
//
// Recording folder ("Recording 2026-12-27 at 21.05.30.cbwrec"):
//   info.json    {"version":1,"w":px,"h":px,"scale":f64,"fps":u64,"seconds":f64,"camera":bool,"mic":bool,"system":bool,
//                 "name":str}. Written at the start with "seconds":0, and again at the end.
//   screen.mov   HEVC, without the pointer. Time 0 of the recording is its first frame.
//   camera.mov   Only with a camera. mic.mov and system.mov are the sounds. All start at time 0, are fragmented so that a
//                crash loses at most a few seconds, and have pauses taken out.
//   pointer.json {"moves":[[t,x,y],...],"clicks":[[t,x,y,button],...],"shapes":[[t,"arrow"|"text"|"hand"|"cross"|"resize_h"|
//                "resize_v"|"grab"|"other"],...]}. t in seconds of recording, x and y from 0 to 1 in the recorded area
//                (outside that range when the pointer is outside), top left first.
//   edit.json    What Blood saved. Never touched here.

// Event byte sent on the shell's pipe, once for each result.
#define CBW_EV_STUDIO 'V'

// One row of `frames` per output frame, CBW_STUDIO_ROW floats each:
//  0 source time in seconds
//  1 zoom (1 shows all of the screen), 2 and 3 the point of the screen (0 to 1) at the middle of the card
//  4 and 5 the pointer (0 to 1 of the screen), 6 its size (1 is normal, 0 hides it), 7 its shape: 0 arrow, 1 text, 2 hand,
//    3 cross, 4 resize_h, 5 resize_v, 6 grab
//  8 click effect progress from 0 to 1, below 0 for none; 9 and 10 where the click was (0 to 1 of the screen)
//  11 how visible the screen card is, 0 to 1
//  12, 13 the middle of the camera picture (0 to 1 of the output), 14 its height as a share of the output height,
//  15 its width divided by its height, 16 how round it is (0 square, 1 a circle or pill), 17 how visible it is, 0 to 1
//  18 how much motion blur, 0 to 1
#define CBW_STUDIO_ROW 19

// `look` is JSON:
// {"w","h":px of the output (even), "fps":u64, "back":[rgb,rgb] (gradient, top left to bottom right), "wallpaper":str (a
//  picture file, "" for the gradient), "pad":f64 (share of the shorter side, 0 to 0.3), "corner":f64 (share of the card's
//  shorter side, 0 to 0.1), "shadow":f64 (0 to 1), "crop":[x,y,w,h] (0 to 1 of the screen), "click_color":rgb,
//  "mirror_camera":bool, "mic":f64, "system":f64 (volumes, 0 to 2),
//  "cuts":[[from,to],...] (the parts of the recording that are kept, in order, in seconds of recording),
//  and optionally
//  "captions":[{"from":f64,"to":f64,"text":str},...] (in seconds of recording, in order; the one covering a frame's source
//  time is drawn over everything), "caption_size":f64 (letter height as a share of the shorter side of the output),
//  "caption_top":bool (else at the bottom), "caption_back":bool (a dark box behind it, else outlined letters)}

// Opens a recording folder and sends {"kind":"opened","folder":str,"info":{...},"pointer":{...}} or
// {"kind":"failed","why":str}. Repairs info.json when a crash left "seconds" at 0.
void cbw_studio_open(const uint8_t *folder, uint64_t len);
void cbw_studio_close(void);

// Sets how it looks and moves. The rows are copied. Returns 1, or 0 when something does not fit together.
uint32_t cbw_studio_set(const uint8_t *look, uint64_t look_len, const float *frames, uint64_t count);

// Draws the still picture for one output frame, no larger than max_h pixels high. A newer request replaces one that is
// waiting. Sends {"kind":"frame"} when it is ready, and cbw_studio_frame returns it.
void cbw_studio_show(uint64_t frame, uint64_t max_h);
// Plays with sound from that output frame, sending {"kind":"frame"} for each picture and {"kind":"ended"} at the end.
void cbw_studio_play(uint64_t frame, uint64_t max_h);
void cbw_studio_pause(void);
// The output frame last drawn, and its CVPixelBuffer (0 for none), valid until the next call.
uint64_t cbw_studio_position(void);
uint64_t cbw_studio_frame(void);

// Peaks of the sound for drawing it, 0 to 1, evenly spread over the whole recording. Returns how many were written.
uint64_t cbw_studio_peaks(float *out, uint64_t count);
// Small pictures of the screen evenly spread over the recording, side by side in one RGBA strip that is returned through
// cbw_studio_take_strip. Sends {"kind":"strip","w":px of the strip,"h":px}.
void cbw_studio_make_strip(uint64_t pictures, uint64_t height);
uint64_t cbw_studio_take_strip(uint8_t *out, uint64_t cap);

// Writes the film. `kind` is 0 for MP4 (H.264), 1 for MP4 (HEVC), 2 for GIF. Writes to a temporary file first and never
// replaces a file. Sends {"kind":"progress","done":0 to 1} now and then, then {"kind":"exported","path":str,"bytes":u64},
// {"kind":"failed","why":str} or {"kind":"cancelled"}.
void cbw_studio_export(const uint8_t *path, uint64_t len, uint32_t kind);
void cbw_studio_cancel_export(void);

uint64_t cbw_studio_result_len(void);
uint64_t cbw_studio_take_result(uint8_t *out, uint64_t cap);

#endif
