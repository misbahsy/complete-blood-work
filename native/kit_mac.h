#ifndef CBW_KIT_MAC_H
#define CBW_KIT_MAC_H

#include <Foundation/Foundation.h>
#include <stdint.h>

// A job named "video.trim" goes to cbw_kit_video(@"trim", ...). It works on the calling thread and
// returns what to answer, or nil with a sentence for the user in *why.
NSDictionary *cbw_kit_images(NSString *job, NSDictionary *args, NSString **why);
NSDictionary *cbw_kit_pdf(NSString *job, NSDictionary *args, NSString **why);
NSDictionary *cbw_kit_video(NSString *job, NSDictionary *args, NSString **why);
NSDictionary *cbw_kit_audio(NSString *job, NSDictionary *args, NSString **why);
NSDictionary *cbw_kit_files(NSString *job, NSDictionary *args, NSString **why);
NSDictionary *cbw_kit_misc(NSString *job, NSDictionary *args, NSString **why);
NSDictionary *cbw_kit_screen(NSString *job, NSDictionary *args, NSString **why);
NSDictionary *cbw_kit_ai(NSString *job, NSDictionary *args, NSString **why);

// An empty hidden file's path in `folder`, for writing before it is given its real name. Whatever is
// left there is removed when the job ends or is cancelled. nil when the folder cannot be written to.
NSString *cbw_kit_temp(NSString *folder, NSString *ending);

// The same promise for a temp file that somebody else writes.
void cbw_kit_unfinished(const uint8_t *path, uint64_t len);

// Gives a finished temp file its name, never replacing anything: "name.ext", "name 2.ext", and so on.
// Returns the full path, or nil.
NSString *cbw_kit_place(NSString *temp, NSString *folder, NSString *name, NSString *ending);

// How far along a slow job is, from 0 to 1.
void cbw_kit_progress(double done);

// Has macOS refuse this process any internet connection, for good. 0 when it could not, which is normal
// when an agent already runs this program in a sandbox.
uint32_t cbw_kit_offline(void);

// The first thing every command does: no half-made files if it is stopped.
void cbw_kit_start(void);

// AI tools for a program that has cut itself off. Start it first; `run` is what the other copy does.
void cbw_ai_broker_start(void);
NSData *cbw_ai_broker_ask(NSData *request);
void cbw_ai_broker_run(void);

// From Blood. The reply's length, then the reply.
uint64_t cbw_kit_call(const uint8_t *job, uint64_t job_len, const uint8_t *args, uint64_t args_len);
uint64_t cbw_kit_take(uint8_t *out, uint64_t cap);

// Runs a tool in a second copy of this program, so that a slow or broken job cannot hold up the
// window. `request` is what the command "run-json" reads. One at a time: a new one ends the last.
void cbw_task_start(uint64_t token, const uint8_t *request, uint64_t len);
void cbw_task_cancel(void);
double cbw_task_progress(void);
uint64_t cbw_task_result_len(void);
uint64_t cbw_task_take_result(uint8_t *out, uint64_t cap);

// The Mac's own text box, laid over the window at a place counted from its top left corner.
void cbw_box_show(uint32_t box, double x, double y, double w, double h, uint32_t can_edit, uint32_t dark);
void cbw_box_hide(uint32_t box);
void cbw_box_set(uint32_t box, const uint8_t *text, uint64_t len);
uint64_t cbw_box_len(uint32_t box);
uint64_t cbw_box_take(uint32_t box, uint8_t *out, uint64_t cap);

#endif
