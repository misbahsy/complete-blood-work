#ifndef CBW_CAPTIONS_MAC_H
#define CBW_CAPTIONS_MAC_H

#include <stdint.h>

// Turns the speech of a recording into words with their times, on this Mac only: Apple's Speech framework with
// on-device recognition required. Also writes subtitle files.

// Event byte sent on the shell's pipe, once for each result.
#define CBW_EV_CAPTIONS 'C'

// Sends {"kind":"languages","languages":[{"id":str,"name":str},...]}: those that work without the internet, the
// system's own language first.
void cbw_captions_languages(void);

// `job` is {"folder":str,"language":str,"system":bool}: hear mic.mov, or system.mov when "system" is true. Asks for
// the Speech Recognition permission the first time. Every answer carries "folder". It sends
// {"kind":"progress","done":0 to 1} now and then, then one of
// {"kind":"done","words":[{"from":s,"to":s,"text":str},...]} (seconds of recording), {"kind":"cancelled"} or
// {"kind":"failed","why":str,"problem":"denied"|""}; "denied" means System Settings can fix it.
// Starting again stops the job that was running.
void cbw_captions_start(const uint8_t *job, uint64_t len);
void cbw_captions_cancel(void);
void cbw_captions_open_privacy_settings(void);

// Writes `text` to `path`, or to "name 2.ext" and so on: a file that is there is never replaced. Sends
// {"kind":"saved","path":str} or {"kind":"unsaved","why":str}.
void cbw_captions_save(const uint8_t *path, uint64_t len, const uint8_t *text, uint64_t text_len);

uint64_t cbw_captions_result_len(void);
uint64_t cbw_captions_take_result(uint8_t *out, uint64_t cap);

#endif
