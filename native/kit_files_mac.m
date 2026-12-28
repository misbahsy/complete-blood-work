#include "kit_mac.h"

#include <CommonCrypto/CommonDigest.h>
#include <ImageIO/ImageIO.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <fts.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/xattr.h>
#include <copyfile.h>
#include <zlib.h>

// zlib is part of macOS; this asks the linker for it.
__asm__(".linker_option \"-lz\"");

// Runs one of the Mac's own command line tools and waits for it.
static BOOL ran(NSString *tool, NSArray<NSString *> *args, NSString *folder) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = args;
    if (folder) task.currentDirectoryURL = [NSURL fileURLWithPath:folder];
    task.standardOutput = task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return NO;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

static NSDictionary *zip(NSDictionary *args, NSString **why) {
    NSArray<NSString *> *files = args[@"files"];
    for (NSString *file in files) if (access(file.fileSystemRepresentation, R_OK) != 0) {
        *why = [NSString stringWithFormat:@"\"%@\" could not be opened. It may have been moved.", file.lastPathComponent];
        return nil;
    }
    NSString *folder = files.firstObject.stringByDeletingLastPathComponent;
    NSString *temp = cbw_kit_temp(folder, @"zip");
    if (!temp) { *why = @"The ZIP cannot be saved next to those files. Try copying them to another folder first."; return nil; }
    NSUInteger done = 0;
    for (NSString *file in files) {
        // -y keeps shortcuts as shortcuts; -X leaves out who owned the files.
        if (!ran(@"/usr/bin/zip", @[@"-r", @"-q", @"-y", @"-X", temp, [@"./" stringByAppendingString:file.lastPathComponent], @"-x", @"*.DS_Store"], file.stringByDeletingLastPathComponent)) {
            *why = @"The ZIP could not be made. Check that the disk is not full.";
            return nil;
        }
        cbw_kit_progress((double)++done / files.count);
    }
    NSString *made = cbw_kit_place(temp, folder, args[@"name"], @"zip");
    if (!made) { *why = @"The ZIP could not be saved."; return nil; }
    return @{@"files": @[made]};
}

#pragma mark - Reading

static NSString *leaf(NSString *path) { return path.lastPathComponent; }

static NSString *said_size(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

static NSString *said_count(unsigned long long n, NSString *one) {
    return [NSString stringWithFormat:@"%@ %@%@", [NSNumberFormatter localizedStringFromNumber:@(n) numberStyle:NSNumberFormatterDecimalStyle], one, n == 1 ? @"" : @"s"];
}

static NSDictionary *row(NSString *label, NSString *value) { return @{@"label": label, @"value": value}; }

// An ordinary file, opened for reading. A pipe or a device would never end.
static int open_file(NSString *path, struct stat *info, NSString **why) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK);
    if (fd < 0 || fstat(fd, info) != 0 || !S_ISREG(info->st_mode)) {
        if (why) *why = fd >= 0 ? [NSString stringWithFormat:@"\"%@\" is not an ordinary file.", leaf(path)]
            : errno == ENOENT ? [NSString stringWithFormat:@"\"%@\" could not be found. It may have been moved.", leaf(path)]
            : [NSString stringWithFormat:@"\"%@\" could not be opened. Your Mac does not allow this app to read it.", leaf(path)];
        if (fd >= 0) close(fd);
        return -1;
    }
    return fd;
}

static NSData *part_of(int fd, off_t from, size_t length) {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    size_t got = 0;
    while (got < length) {
        ssize_t n = pread(fd, (char *)data.mutableBytes + got, length - got, from + (off_t)got);
        if (n <= 0) break;
        got += (size_t)n;
    }
    data.length = got;
    return data;
}

static NSString *hex_of(const unsigned char *bytes, size_t n) {
    NSMutableString *out = [NSMutableString string];
    for (size_t i = 0; i < n; i++) [out appendFormat:@"%02x", bytes[i]];
    return out;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations" // MD5 and SHA-1 are asked for to check old downloads

// The fingerprint of a file, or nil if it cannot be read. `tick` hears how many bytes went by.
static NSString *digest(NSString *path, NSString *kind, unsigned long long limit, void (^tick)(unsigned long long)) {
    struct stat info;
    int fd = open_file(path, &info, NULL);
    if (fd < 0) return nil;
    CC_MD5_CTX md5; CC_SHA1_CTX sha1; CC_SHA256_CTX sha256; CC_SHA512_CTX sha512;
    CC_MD5_Init(&md5); CC_SHA1_Init(&sha1); CC_SHA256_Init(&sha256); CC_SHA512_Init(&sha512);
    NSMutableData *buffer = [NSMutableData dataWithLength:1 << 20];
    unsigned long long total = 0;
    ssize_t n = 0;
    while (total < limit && (n = read(fd, buffer.mutableBytes, (size_t)MIN(limit - total, buffer.length))) > 0) {
        const void *b = buffer.bytes;
        if ([kind isEqualToString:@"MD5"]) CC_MD5_Update(&md5, b, (CC_LONG)n);
        else if ([kind isEqualToString:@"SHA-1"]) CC_SHA1_Update(&sha1, b, (CC_LONG)n);
        else if ([kind isEqualToString:@"SHA-512"]) CC_SHA512_Update(&sha512, b, (CC_LONG)n);
        else CC_SHA256_Update(&sha256, b, (CC_LONG)n);
        total += (unsigned long long)n;
        if (tick) tick((unsigned long long)n);
    }
    close(fd);
    if (n < 0) return nil;
    unsigned char out[CC_SHA512_DIGEST_LENGTH];
    if ([kind isEqualToString:@"MD5"]) { CC_MD5_Final(out, &md5); return hex_of(out, CC_MD5_DIGEST_LENGTH); }
    if ([kind isEqualToString:@"SHA-1"]) { CC_SHA1_Final(out, &sha1); return hex_of(out, CC_SHA1_DIGEST_LENGTH); }
    if ([kind isEqualToString:@"SHA-512"]) { CC_SHA512_Final(out, &sha512); return hex_of(out, CC_SHA512_DIGEST_LENGTH); }
    CC_SHA256_Final(out, &sha256);
    return hex_of(out, CC_SHA256_DIGEST_LENGTH);
}

#pragma clang diagnostic pop

static NSDictionary *read_text(NSDictionary *args, NSString **why) {
    NSString *path = args[@"path"];
    struct stat info;
    int fd = open_file(path, &info, why);
    if (fd < 0) return nil;
    if (info.st_size > 20 * 1000 * 1000) { close(fd); *why = @"That file is over 20 MB, which is too large for this tool."; return nil; }
    NSData *data = part_of(fd, 0, (size_t)info.st_size);
    close(fd);
    const unsigned char *b = data.bytes;
    NSString *text = nil, *note = @"";
    if (data.length >= 2 && ((b[0] == 0xff && b[1] == 0xfe) || (b[0] == 0xfe && b[1] == 0xff))) {
        text = [[NSString alloc] initWithData:data encoding:NSUTF16StringEncoding];
    } else if (memchr(b, 0, data.length)) {
        *why = @"That is not a text file. Save it as CSV first.";
        return nil;
    } else {
        text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) {
            text = [[NSString alloc] initWithData:data encoding:NSWindowsCP1252StringEncoding];
            note = @"The file was read as Windows text.";
        }
    }
    if (!text) { *why = @"The letters in that file could not be read."; return nil; }
    return @{@"text": text, @"note": note};
}

static NSDictionary *save_text(NSDictionary *args, NSString **why) {
    NSString *folder = args[@"folder"], *ending = args[@"ending"];
    NSString *temp = cbw_kit_temp(folder, ending);
    NSData *data = [args[@"text"] dataUsingEncoding:NSUTF8StringEncoding];
    if (!temp || ![data writeToFile:temp options:0 error:nil]) { *why = @"The result cannot be saved next to that file. Check that the folder can be changed."; return nil; }
    NSString *made = cbw_kit_place(temp, folder, args[@"name"], ending);
    if (!made) { *why = @"The result could not be saved."; return nil; }
    return @{@"files": @[made]};
}

#pragma mark - What a file is

static BOOL starts(NSData *data, size_t at, const char *bytes, size_t n) {
    return data.length >= at + n && memcmp((const char *)data.bytes + at, bytes, n) == 0;
}
#define IS(at, literal) starts(head, at, literal, sizeof(literal) - 1)

// What the first bytes say a file is, and the endings that usually go with it.
static NSArray<NSString *> *sniff(NSData *head, NSData *tail) {
    if (!head.length) return @[@"Empty file", @""];
    if (IS(0, "\x89PNG\r\n\x1a\n")) return @[@"PNG picture", @"png"];
    if (IS(0, "\xff\xd8\xff")) return @[@"JPEG picture", @"jpg jpeg"];
    if (IS(0, "GIF87a") || IS(0, "GIF89a")) return @[@"GIF picture", @"gif"];
    if (IS(0, "II*\0") || IS(0, "MM\0*")) return @[@"TIFF picture or camera raw photo", @"tif tiff dng cr2 nef arw"];
    if (IS(0, "BM")) return @[@"BMP picture", @"bmp"];
    if (IS(0, "8BPS")) return @[@"Photoshop picture", @"psd"];
    if (IS(0, "icns")) return @[@"Mac icon", @"icns"];
    if (IS(0, "\0\0\x01\0")) return @[@"Windows icon", @"ico"];
    if (IS(0, "RIFF") && IS(8, "WEBP")) return @[@"WebP picture", @"webp"];
    if (IS(0, "RIFF") && IS(8, "WAVE")) return @[@"WAV sound", @"wav"];
    if (IS(0, "RIFF") && IS(8, "AVI ")) return @[@"AVI video", @"avi"];
    if (IS(0, "FORM") && (IS(8, "AIFF") || IS(8, "AIFC"))) return @[@"AIFF sound", @"aif aiff aifc"];
    if (IS(4, "ftyp")) {
        if (IS(8, "heic") || IS(8, "heix") || IS(8, "mif1")) return @[@"HEIC picture", @"heic heif"];
        if (IS(8, "avif")) return @[@"AVIF picture", @"avif"];
        if (IS(8, "qt  ")) return @[@"QuickTime video", @"mov qt"];
        if (IS(8, "M4A ") || IS(8, "M4B ")) return @[@"M4A sound", @"m4a m4b"];
        return @[@"MP4 video", @"mp4 m4v mov m4a 3gp"];
    }
    if (IS(4, "moov") || IS(4, "mdat") || IS(4, "wide")) return @[@"QuickTime video", @"mov mp4"];
    if (IS(0, "ID3") || IS(0, "\xff\xfb") || IS(0, "\xff\xf3") || IS(0, "\xff\xf2")) return @[@"MP3 sound", @"mp3"];
    if (IS(0, "fLaC")) return @[@"FLAC sound", @"flac"];
    if (IS(0, "OggS")) return @[@"Ogg sound or video", @"ogg oga ogv opus"];
    if (IS(0, "\x1a\x45\xdf\xa3")) return @[@"Matroska or WebM video", @"mkv webm mka"];
    if (IS(0, "%PDF-")) return @[@"PDF document", @"pdf ai"];
    if (IS(0, "{\\rtf")) return @[@"Rich text document", @"rtf"];
    if (IS(0, "PK\x03\x04") || IS(0, "PK\x05\x06")) return @[@"ZIP archive", @"zip"];
    if (IS(0, "\x1f\x8b")) return @[@"Gzip compressed file", @"gz tgz"];
    if (IS(0, "BZh")) return @[@"Bzip2 compressed file", @"bz2 tbz"];
    if (IS(0, "\xfd" "7zXZ\0")) return @[@"XZ compressed file", @"xz txz"];
    if (IS(0, "7z\xbc\xaf\x27\x1c")) return @[@"7-Zip archive", @"7z"];
    if (IS(0, "Rar!\x1a\x07")) return @[@"RAR archive", @"rar"];
    if (IS(257, "ustar")) return @[@"Tar archive", @"tar"];
    if (IS(0, "xar!")) return @[@"Mac installer package", @"pkg xar"];
    if (tail.length >= 512 && memcmp((const char *)tail.bytes + tail.length - 512, "koly", 4) == 0) return @[@"Mac disk image", @"dmg"];
    if (IS(0, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")) return @[@"Old Microsoft Office document", @"doc xls ppt msg msi"];
    if (IS(0, "SQLite format 3\0")) return @[@"SQLite database", @"sqlite sqlite3 db"];
    if (IS(0, "bplist00")) return @[@"Mac settings file (binary property list)", @"plist webloc"];
    if (IS(0, "\xcf\xfa\xed\xfe") || IS(0, "\xce\xfa\xed\xfe")) return @[@"Mac program", @"dylib o bundle"];
    if (IS(0, "\xca\xfe\xba\xbe")) return head.length > 7 && ((const unsigned char *)head.bytes)[7] < 40 ? @[@"Mac program for two kinds of chip", @"dylib o bundle"] : @[@"Java class", @"class"];
    if (IS(0, "\x7f" "ELF")) return @[@"Linux program", @"so o bin"];
    if (IS(0, "MZ")) return @[@"Windows program", @"exe dll sys"];
    if (IS(0, "wOFF") || IS(0, "wOF2")) return @[@"Web font", @"woff woff2"];
    if (IS(0, "\0\x01\0\0") || IS(0, "true")) return @[@"TrueType font", @"ttf"];
    if (IS(0, "OTTO")) return @[@"OpenType font", @"otf"];
    if (IS(0, "ttcf")) return @[@"Font collection", @"ttc"];
    if (IS(0, "#!")) return @[@"Script", @""];
    if (IS(0, "\xff\xfe") || IS(0, "\xfe\xff")) return @[@"Text (UTF-16)", @""];
    if (memchr(head.bytes, 0, head.length)) return @[@"Unknown kind of data", @""];
    // The last letter may be cut in half by where the sample stops.
    NSString *text = nil;
    for (NSUInteger cut = 0; cut < 4 && cut < head.length && !text; cut++)
        text = [[NSString alloc] initWithData:[head subdataWithRange:NSMakeRange(0, head.length - cut)] encoding:NSUTF8StringEncoding];
    if (!text) return @[@"Unknown kind of data, perhaps text in an old encoding", @""];
    NSString *start = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if ([start hasPrefix:@"\ufeff"]) start = [start substringFromIndex:1];
    if ([start hasPrefix:@"<!doctype html"] || [start hasPrefix:@"<html"]) return @[@"Web page (HTML)", @"html htm"];
    if ([start hasPrefix:@"<svg"] || ([start hasPrefix:@"<?xml"] && [start containsString:@"<svg"])) return @[@"SVG drawing", @"svg"];
    if ([start hasPrefix:@"<?xml"]) return @[@"XML text", @"xml plist svg"];
    if ([start hasPrefix:@"{"] || [start hasPrefix:@"["]) return @[@"Text that looks like JSON", @"json"];
    return @[@"Plain text", @""];
}

#pragma mark - ZIP

@interface CbwEntry : NSObject {
@public
    NSString *name;
    uint64_t packed, size, at;
    uint32_t crc, mode, when;
    uint16_t method, flags;
}
@end
@implementation CbwEntry
@end

static uint16_t u16(const unsigned char *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t u32(const unsigned char *p) { return (uint32_t)u16(p) | (uint32_t)u16(p + 2) << 16; }
static uint64_t u64(const unsigned char *p) { return (uint64_t)u32(p) | (uint64_t)u32(p + 4) << 32; }

// The ZIP's own table of contents. nil when the file is not a ZIP that can be read.
static NSArray<CbwEntry *> *contents(int fd, uint64_t length, NSString **why) {
    *why = @"That ZIP file is damaged, or it is not a ZIP file.";
    size_t window = (size_t)MIN(length, 65557 + 20);
    NSData *end = part_of(fd, (off_t)(length - window), window);
    const unsigned char *b = end.bytes;
    if (end.length < 22) return nil;
    long at = (long)end.length - 22;
    while (at >= 0 && u32(b + at) != 0x06054b50) at--;
    if (at < 0) return nil;
    uint64_t count = u16(b + at + 10), size = u32(b + at + 12), offset = u32(b + at + 16);
    if (at >= 20 && u32(b + at - 20) == 0x07064b50) { // ZIP64
        NSData *big = part_of(fd, (off_t)u64(b + at - 20 + 8), 56);
        const unsigned char *z = big.bytes;
        if (big.length < 56 || u32(z) != 0x06064b50) return nil;
        count = u64(z + 32); size = u64(z + 40); offset = u64(z + 48);
    }
    if (size > 64 * 1000 * 1000 || offset > length || size > length - offset) return nil;
    NSData *table = part_of(fd, (off_t)offset, (size_t)size);
    const unsigned char *t = table.bytes;
    NSMutableArray<CbwEntry *> *out = [NSMutableArray array];
    size_t p = 0;
    while (p + 46 <= table.length && u32(t + p) == 0x02014b50) {
        CbwEntry *e = [CbwEntry new];
        e->flags = u16(t + p + 8);
        e->method = u16(t + p + 10);
        e->when = u32(t + p + 12);
        e->crc = u32(t + p + 16);
        e->packed = u32(t + p + 20);
        e->size = u32(t + p + 24);
        size_t n = u16(t + p + 28), x = u16(t + p + 30), c = u16(t + p + 32);
        e->mode = t[p + 5] == 3 ? u32(t + p + 38) >> 16 : 0;
        e->at = u32(t + p + 42);
        if (p + 46 + n + x + c > table.length) return nil;
        const unsigned char *extra = t + p + 46 + n;
        for (size_t q = 0; q + 4 <= x; ) {
            size_t len = u16(extra + q + 2);
            if (q + 4 + len > x) break;
            if (u16(extra + q) == 1) {
                const unsigned char *v = extra + q + 4, *stop = v + len;
                if (e->size == 0xffffffff && v + 8 <= stop) { e->size = u64(v); v += 8; }
                if (e->packed == 0xffffffff && v + 8 <= stop) { e->packed = u64(v); v += 8; }
                if (e->at == 0xffffffff && v + 8 <= stop) { e->at = u64(v); }
            }
            q += 4 + len;
        }
        e->name = [[NSString alloc] initWithBytes:t + p + 46 length:n encoding:NSUTF8StringEncoding]
            ?: [[NSString alloc] initWithBytes:t + p + 46 length:n encoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingDOSLatinUS)];
        if (!e->name) return nil;
        e->name = [e->name stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        [out addObject:e];
        p += 46 + n + x + c;
    }
    if (out.count != count && (count != 0xffff)) return nil;
    *why = nil;
    return out;
}

// Stays inside the folder it is opened into.
static BOOL safe_name(NSString *name) {
    if (!name.length || [name hasPrefix:@"/"] || [name rangeOfString:@"\0"].location != NSNotFound) return NO;
    for (NSString *part in [name componentsSeparatedByString:@"/"]) if ([part isEqualToString:@".."]) return NO;
    return YES;
}

// Bits the Mac adds on its own, not part of what was packed.
static BOOL clutter(NSString *name) {
    return [name hasPrefix:@"__MACOSX/"] || [name.lastPathComponent isEqualToString:@".DS_Store"];
}

static NSDictionary *zip_list(NSDictionary *args, NSString **why) {
    NSString *path = args[@"path"];
    struct stat info;
    int fd = open_file(path, &info, why);
    if (fd < 0) return nil;
    NSArray<CbwEntry *> *all = contents(fd, (uint64_t)info.st_size, why);
    close(fd);
    if (!all) return nil;
    NSMutableArray *lines = [NSMutableArray array];
    unsigned long long files = 0, total = 0;
    BOOL locked = NO, unsafe = NO, links = NO;
    for (CbwEntry *e in all) {
        if (clutter(e->name) || [e->name hasSuffix:@"/"]) continue;
        files++;
        total += e->size;
        locked |= (e->flags & 1) != 0;
        unsafe |= !safe_name(e->name);
        links |= S_ISLNK(e->mode);
        if (lines.count < 5000) [lines addObject:[NSString stringWithFormat:@"%@  (%@)", e->name, said_size(e->size)]];
    }
    NSMutableArray *notes = [NSMutableArray array];
    if (files > lines.count) [notes addObject:@"Only the first 5,000 files are listed."];
    if (locked) [notes addObject:@"It is protected with a password."];
    if (unsafe) [notes addObject:@"Careful: it holds names that try to reach outside the folder, so it will not be opened here."];
    if (links) [notes addObject:@"It holds shortcuts, which are left out when it is opened here."];
    return @{@"answer": said_count(files, @"file"), @"text": [lines componentsJoinedByString:@"\n"],
             @"rows": @[row(@"Size when opened", said_size(total)), row(@"Size of the ZIP", said_size((unsigned long long)info.st_size))],
             @"note": [notes componentsJoinedByString:@" "]};
}

// Unpacks one entry into a new file, checking that it comes out whole.
static BOOL unpack(int fd, CbwEntry *e, int out) {
    NSData *local = part_of(fd, (off_t)e->at, 30);
    const unsigned char *l = local.bytes;
    if (local.length < 30 || u32(l) != 0x04034b50) return NO;
    off_t from = (off_t)(e->at + 30 + u16(l + 26) + u16(l + 28));
    NSMutableData *buffer = [NSMutableData dataWithLength:1 << 18];
    uint64_t left = e->packed, made = 0;
    uLong crc = crc32(0, Z_NULL, 0);
    z_stream z = {0};
    if (e->method == 8 && inflateInit2(&z, -MAX_WBITS) != Z_OK) return NO;
    BOOL good = YES, ended = e->method == 0;
    while (good && left > 0) {
        NSData *in = part_of(fd, from, (size_t)MIN(left, 1 << 18));
        if (!in.length) { good = NO; break; }
        from += (off_t)in.length;
        left -= in.length;
        if (e->method == 0) {
            made += in.length;
            crc = crc32(crc, in.bytes, (uInt)in.length);
            good = made <= e->size && write(out, in.bytes, in.length) == (ssize_t)in.length;
            continue;
        }
        z.next_in = (Bytef *)in.bytes;
        z.avail_in = (uInt)in.length;
        do {
            z.next_out = buffer.mutableBytes;
            z.avail_out = (uInt)buffer.length;
            int state = inflate(&z, Z_NO_FLUSH);
            if (state != Z_OK && state != Z_STREAM_END && state != Z_BUF_ERROR) { good = NO; break; }
            size_t n = buffer.length - z.avail_out;
            made += n;
            crc = crc32(crc, buffer.bytes, (uInt)n);
            // More than it said it would be: stop before the disk fills.
            good = made <= e->size && write(out, buffer.bytes, n) == (ssize_t)n;
            ended = state == Z_STREAM_END;
        } while (good && !ended && (z.avail_in > 0 || z.avail_out == 0));
    }
    if (e->method == 8) inflateEnd(&z);
    return good && ended && made == e->size && crc == e->crc;
}

static time_t dos_time(uint32_t when) {
    struct tm t = {0};
    t.tm_year = (int)(when >> 25) + 80;
    t.tm_mon = (int)((when >> 21) & 15) - 1;
    t.tm_mday = (int)(when >> 16) & 31;
    t.tm_hour = (int)(when >> 11) & 31;
    t.tm_min = (int)(when >> 5) & 63;
    t.tm_sec = (int)(when & 31) * 2;
    t.tm_isdst = -1;
    return mktime(&t);
}

static BOOL wanted(NSString *name, NSArray<NSString *> *only) {
    if (!only.count) return YES;
    for (NSString *word in only) {
        if ([word containsString:@"*"] || [word containsString:@"?"]) {
            if (fnmatch(word.UTF8String, name.lastPathComponent.UTF8String, FNM_CASEFOLD) == 0) return YES;
        } else if ([name localizedCaseInsensitiveContainsString:word]) return YES;
    }
    return NO;
}

// The mark starts with flags in base 16. One of them says that the user already agreed to open the file,
// which was true for the ZIP and not for what is inside it.
static ssize_t unapproved(char *mark, ssize_t length, size_t room) {
    NSString *text = [[NSString alloc] initWithBytes:mark length:(NSUInteger)length encoding:NSUTF8StringEncoding];
    NSRange end = [text rangeOfString:@";"];
    unsigned flags = 0;
    if (end.location != NSNotFound && [[NSScanner scannerWithString:[text substringToIndex:end.location]] scanHexInt:&flags])
        text = [NSString stringWithFormat:@"%04x%@", (flags & ~0x40u) | 1u, [text substringFromIndex:end.location]];
    else text = [NSString stringWithFormat:@"0081;%08lx;Complete Blood Work;", (unsigned long)time(NULL)];
    return MIN((ssize_t)room - 1, (ssize_t)snprintf(mark, room, "%s", text.UTF8String));
}

// Puts the "downloaded from the internet" mark on a folder and on everything in it. macOS checks an
// app's mark on the app's own folder, so marking the files alone would let it open unasked.
static BOOL mark_all(NSString *root, const char *mark, size_t length) {
    char *paths[] = {(char *)root.fileSystemRepresentation, NULL};
    FTS *tree = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!tree) return NO;
    BOOL good = YES;
    FTSENT *e;
    while (good && (errno = 0, e = fts_read(tree))) {
        if (e->fts_info == FTS_DP) continue;
        good = e->fts_info != FTS_DNR && e->fts_info != FTS_ERR && e->fts_info != FTS_NS
            && setxattr(e->fts_path, "com.apple.quarantine", mark, length, 0, XATTR_NOFOLLOW) == 0;
    }
    if (errno) good = NO;
    fts_close(tree);
    return good;
}

// A folder with one of these endings is something the Mac would run or install, not a plain folder.
static NSString *plain_folder_name(NSString *name) {
    NSString *clean = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSArray *bundles = @[@"app", @"pkg", @"mpkg", @"bundle", @"framework", @"plugin", @"prefpane", @"workflow", @"command", @"kext", @"saver",
                         @"appex", @"xpc", @"component", @"qlgenerator", @"mdimporter", @"wdgt", @"action", @"service", @"tool", @"terminal"];
    return [bundles containsObject:clean.pathExtension.lowercaseString] ? [clean stringByAppendingString:@" files"] : clean;
}

static NSDictionary *unzip(NSDictionary *args, NSString **why) {
    NSString *path = args[@"path"];
    struct stat info;
    int fd = open_file(path, &info, why);
    if (fd < 0) return nil;
    NSArray<CbwEntry *> *all = contents(fd, (uint64_t)info.st_size, why);
    if (!all) { close(fd); return nil; }
    NSMutableArray<NSString *> *only = [NSMutableArray array];
    for (NSString *word in [args[@"only"] componentsSeparatedByString:@","]) {
        NSString *clean = [word stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (clean.length) [only addObject:clean];
    }
    NSMutableArray<CbwEntry *> *take = [NSMutableArray array];
    unsigned long long total = 0, links = 0;
    for (CbwEntry *e in all) {
        // One bad name and nothing is opened: an honest ZIP never has one.
        if (!safe_name(e->name)) *why = @"This ZIP holds files that try to land outside the folder, so it was not opened. It may be harmful.";
        else if (clutter(e->name) || !wanted(e->name, only)) continue;
        else if (S_ISLNK(e->mode)) { links++; continue; }
        else if (e->flags & 1) *why = @"This ZIP is protected with a password. Open it with a double click in Finder instead.";
        else if (e->method != 0 && e->method != 8 && ![e->name hasSuffix:@"/"]) *why = @"This ZIP uses a kind of packing that cannot be opened here. Try a double click in Finder.";
        if (*why) { close(fd); return nil; }
        if (e->size > ULLONG_MAX / 2 - total) total = ULLONG_MAX / 2; else total += e->size;
        [take addObject:e];
    }
    if (!take.count) { close(fd); *why = only.count ? @"Nothing in the ZIP matches that." : @"The ZIP is empty."; return nil; }
    // A tiny file that swells to gigabytes is made to fill the disk.
    if (total > 1000000000ULL && total / 200 > (unsigned long long)info.st_size) {
        close(fd);
        *why = [NSString stringWithFormat:@"This ZIP would grow to %@, far more than is normal, so it was not opened. It may be harmful.", said_size(total)];
        return nil;
    }
    NSString *folder = path.stringByDeletingLastPathComponent;
    struct statfs disk;
    if (statfs(folder.fileSystemRepresentation, &disk) == 0 && total > (unsigned long long)disk.f_bavail * disk.f_bsize) {
        close(fd);
        *why = [NSString stringWithFormat:@"There is not enough free space. It needs %@.", said_size(total)];
        return nil;
    }
    // Files from a downloaded ZIP stay marked as downloaded, so the Mac still checks them.
    char mark[4096];
    ssize_t marked = fgetxattr(fd, "com.apple.quarantine", mark, sizeof mark, 0, 0);
    if (marked > 0) marked = unapproved(mark, marked, sizeof mark);
    if (marked < 0 && errno != ENOATTR && errno != ENOTSUP) {
        close(fd);
        *why = @"The ZIP's download warning could not be read, so it was not opened. Try a double click in Finder.";
        return nil;
    }
    NSString *temp = cbw_kit_temp(folder, @"tmp");
    if (!temp || mkdir(temp.fileSystemRepresentation, 0755) != 0) {
        close(fd);
        *why = @"A folder cannot be made next to the ZIP. Copy the ZIP to another folder first.";
        return nil;
    }
    NSMutableDictionary<NSString *, NSNumber *> *locked = [NSMutableDictionary dictionary];
    unsigned long long done = 0, files = 0, twice = 0;
    for (CbwEntry *e in take) {
        NSString *to = [temp stringByAppendingPathComponent:e->name];
        BOOL is_folder = [e->name hasSuffix:@"/"];
        NSString *parent = is_folder ? to : to.stringByDeletingLastPathComponent;
        if (![NSFileManager.defaultManager createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil]) {
            *why = @"Part of the ZIP could not be unpacked. Some names in it clash.";
            break;
        }
        if (is_folder) continue;
        int out = open(to.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, e->mode & 0111 ? 0755 : 0644);
        if (out < 0 && errno == EEXIST) { twice++; continue; }
        BOOL good = out >= 0 && unpack(fd, e, out);
        if (good) {
            struct timeval times[2] = {{dos_time(e->when), 0}, {dos_time(e->when), 0}};
            futimes(out, times);
        }
        if (out >= 0) close(out);
        if (!good) { *why = [NSString stringWithFormat:@"\"%@\" could not be unpacked. The ZIP is damaged or the disk is full.", e->name.lastPathComponent]; break; }
        // Made read-only only after marking, which needs to write.
        if (e->mode && !(e->mode & 0200)) locked[to] = @(e->mode & 0111 ? 0555 : 0444);
        files++;
        done += e->size;
        cbw_kit_progress(total ? (double)done / total : 1);
    }
    close(fd);
    if (!*why && marked >= 0 && !mark_all(temp, mark, (size_t)marked))
        *why = @"The download warning could not be put on the unpacked files, so nothing was kept. Try a double click in Finder.";
    if (*why) {
        [NSFileManager.defaultManager removeItemAtPath:temp error:nil];
        return nil;
    }
    for (NSString *file in locked) chmod(file.fileSystemRepresentation, locked[file].unsignedShortValue);
    NSString *made = cbw_kit_place(temp, folder, plain_folder_name(path.lastPathComponent.stringByDeletingPathExtension), @"");
    if (!made) { *why = @"The folder could not be saved."; return nil; }
    NSMutableArray *notes = [NSMutableArray array];
    if (links) [notes addObject:[NSString stringWithFormat:@"%@ left out.", said_count(links, @"shortcut")]];
    if (twice) [notes addObject:[NSString stringWithFormat:@"%@ with a repeated name left out.", said_count(twice, @"file")]];
    return @{@"answer": [said_count(files, @"file") stringByAppendingString:@" unpacked"], @"files": @[made], @"note": [notes componentsJoinedByString:@" "]};
}

#pragma mark - One file

static NSString *said_date(time_t when) {
    return [NSDateFormatter localizedStringFromDate:[NSDate dateWithTimeIntervalSince1970:when] dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle];
}

static NSDictionary *file_info(NSDictionary *args, NSString **why) {
    NSString *path = args[@"path"];
    struct stat info;
    int fd = open_file(path, &info, why);
    if (fd < 0) return nil;
    uint64_t length = (uint64_t)info.st_size;
    NSData *head = part_of(fd, 0, (size_t)MIN(length, 65536));
    NSData *tail = length >= 512 ? part_of(fd, (off_t)length - 512, 512) : nil;
    NSArray<NSString *> *found = sniff(head, tail);
    NSString *kind = found[0], *endings = found[1];
    if ([kind isEqualToString:@"ZIP archive"]) { // Office documents and apps are ZIPs inside
        NSString *ignored = nil;
        NSMutableSet *names = [NSMutableSet set];
        for (CbwEntry *e in contents(fd, length, &ignored)) [names addObject:e->name];
        NSArray *inside = @[@[@"word/document.xml", @"Word document", @"docx docm"], @[@"xl/workbook.xml", @"Excel workbook", @"xlsx xlsm"],
                            @[@"ppt/presentation.xml", @"PowerPoint presentation", @"pptx pptm"], @[@"META-INF/MANIFEST.MF", @"Java archive", @"jar apk war"],
                            @[@"AndroidManifest.xml", @"Android app", @"apk"], @[@"META-INF/container.xml", @"EPUB book", @"epub"], @[@"content.xml", @"OpenDocument file", @"odt ods odp"]];
        for (NSArray *one in inside) if ([names containsObject:one[0]]) { kind = one[1]; endings = one[2]; break; }
    }
    close(fd);
    NSString *ending = path.pathExtension.lowercaseString, *note = @"";
    if (ending.length && endings.length && ![[endings componentsSeparatedByString:@" "] containsObject:ending] && !([kind isEqualToString:@"ZIP archive"]))
        note = [NSString stringWithFormat:@"The name ends in .%@, but the contents are those of: %@.", ending, kind];
    if ([args[@"type_only"] boolValue]) return @{@"answer": kind, @"rows": endings.length ? @[row(@"Usual endings", endings)] : @[], @"note": note};
    NSMutableArray *rows = [NSMutableArray array];
    [rows addObject:row(@"Name", leaf(path))];
    [rows addObject:row(@"Size", [NSString stringWithFormat:@"%@ (%llu bytes)", said_size(length), length])];
    NSString *says = nil;
    [[NSURL fileURLWithPath:path] getResourceValue:&says forKey:NSURLLocalizedTypeDescriptionKey error:nil];
    if (says) [rows addObject:row(@"Finder calls it", says)];
    [rows addObject:row(@"Created", said_date(info.st_birthtimespec.tv_sec))];
    [rows addObject:row(@"Changed", said_date(info.st_mtimespec.tv_sec))];
    [rows addObject:row(@"Permissions", [NSString stringWithFormat:@"%o", info.st_mode & 07777])];
    CGImageSourceRef image = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (image) {
        NSDictionary *about = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(image, 0, NULL));
        NSNumber *w = about[(id)kCGImagePropertyPixelWidth], *h = about[(id)kCGImagePropertyPixelHeight];
        if (w && h) [rows addObject:row(@"Picture size", [NSString stringWithFormat:@"%@ × %@ pixels", w, h])];
        NSString *camera = about[(id)kCGImagePropertyTIFFDictionary][(id)kCGImagePropertyTIFFModel];
        if (camera) [rows addObject:row(@"Camera", camera)];
        if (about[(id)kCGImagePropertyGPSDictionary]) [rows addObject:row(@"Place", @"The picture records where it was taken")];
        CFRelease(image);
    }
    CGPDFDocumentRef pdf = [kind isEqualToString:@"PDF document"] ? CGPDFDocumentCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path]) : NULL;
    if (pdf) {
        size_t pages = CGPDFDocumentGetNumberOfPages(pdf);
        if (pages) [rows addObject:row(@"Pages", [NSString stringWithFormat:@"%zu", pages])];
        CGPDFDocumentRelease(pdf);
    }
    NSData *first = head.length > 16 ? [head subdataWithRange:NSMakeRange(0, 16)] : head;
    NSMutableString *bytes = [NSMutableString string];
    for (NSUInteger i = 0; i < first.length; i++) [bytes appendFormat:@"%02x ", ((const unsigned char *)first.bytes)[i]];
    [rows addObject:row(@"First bytes", [bytes stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet])];
    __block unsigned long long done = 0;
    NSString *sum = digest(path, @"SHA-256", ULLONG_MAX, ^(unsigned long long n) { done += n; cbw_kit_progress(length ? (double)done / length : 1); });
    if (sum) [rows addObject:row(@"SHA-256", sum)];
    return @{@"answer": kind, @"rows": rows, @"note": note};
}

static NSDictionary *hex(NSDictionary *args, NSString **why) {
    NSString *path = args[@"path"], *find = args[@"find"];
    struct stat info;
    int fd = open_file(path, &info, why);
    if (fd < 0) return nil;
    uint64_t length = (uint64_t)info.st_size, from = [args[@"from"] unsignedLongLongValue], want = [args[@"length"] unsignedLongLongValue];
    NSMutableArray *rows = [NSMutableArray array];
    NSString *answer = [NSString stringWithFormat:@"%@", said_size(length)];
    if (find.length) {
        NSData *needle = [[NSData alloc] initWithBase64EncodedString:find options:0];
        NSMutableArray *places = [NSMutableArray array];
        unsigned long long hits = 0;
        uint64_t at = 0, step = 1 << 20;
        while (needle.length && at < length) {
            @autoreleasepool {
                NSData *chunk = part_of(fd, (off_t)at, (size_t)(step + needle.length - 1));
                if (!chunk.length) break;
                NSRange look = NSMakeRange(0, chunk.length), hit;
                while ((hit = [chunk rangeOfData:needle options:0 range:look]).location != NSNotFound && hit.location < step) {
                    if (!hits) from = (at + hit.location) / 16 * 16;
                    if (places.count < 20) [places addObject:[NSString stringWithFormat:@"%llu", at + hit.location]];
                    hits++;
                    look = NSMakeRange(hit.location + 1, chunk.length - hit.location - 1);
                }
            }
            at += step;
            cbw_kit_progress(MIN(1, (double)at / length));
        }
        answer = hits ? [NSString stringWithFormat:@"Found %@", said_count(hits, @"time")] : @"Not found";
        if (hits) [rows addObject:row(@"At byte", [places componentsJoinedByString:@", "])];
    }
    NSData *data = from < length ? part_of(fd, (off_t)from, (size_t)MIN(want, length - from)) : [NSData data];
    close(fd);
    const unsigned char *b = data.bytes;
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < data.length; i += 16) {
        [out appendFormat:@"%08llx  ", from + i];
        for (NSUInteger k = 0; k < 16; k++) [out appendFormat:i + k < data.length ? @"%02x " : @"   ", i + k < data.length ? b[i + k] : 0];
        [out appendString:@" "];
        for (NSUInteger k = i; k < i + 16 && k < data.length; k++) [out appendFormat:@"%c", b[k] >= 32 && b[k] < 127 ? b[k] : '.'];
        [out appendString:@"\n"];
    }
    return @{@"answer": answer, @"text": out, @"rows": rows, @"note": from >= length && length ? @"That start is past the end of the file." : @""};
}

static NSDictionary *fingerprint(NSDictionary *args, NSString **why) {
    NSString *path = args[@"path"];
    struct stat info;
    int fd = open_file(path, &info, why);
    if (fd < 0) return nil;
    close(fd);
    unsigned long long length = (unsigned long long)info.st_size;
    __block unsigned long long done = 0;
    NSString *sum = digest(path, args[@"kind"], ULLONG_MAX, ^(unsigned long long n) { done += n; cbw_kit_progress(length ? (double)done / length : 1); });
    if (!sum) { *why = @"The file could not be read to the end."; return nil; }
    return @{@"answer": sum};
}

// The position of the first byte that differs, -1 for none, -2 if one cannot be read.
static long long first_difference(NSString *a, NSString *b, NSString **why) {
    struct stat ia, ib;
    int x = open_file(a, &ia, why), y = x < 0 ? -1 : open_file(b, &ib, why);
    if (x < 0 || y < 0) { if (x >= 0) close(x); return -2; }
    long long out = -1;
    for (uint64_t at = 0; out == -1; at += 1 << 20) {
        @autoreleasepool {
            NSData *p = part_of(x, (off_t)at, 1 << 20), *q = part_of(y, (off_t)at, 1 << 20);
            if (![p isEqualToData:q]) {
                size_t i = 0, n = MIN(p.length, q.length);
                while (i < n && ((const char *)p.bytes)[i] == ((const char *)q.bytes)[i]) i++;
                out = (long long)(at + i);
            } else if (p.length < 1 << 20) {
                if (at + p.length < (uint64_t)ia.st_size) out = -2;
                break;
            }
        }
    }
    close(x);
    close(y);
    return out;
}

static NSDictionary *compare(NSDictionary *args, NSString **why) {
    NSString *a = args[@"first"], *b = args[@"second"];
    long long at = first_difference(a, b, why);
    if (at == -2) { if (!*why) *why = @"One of the files could not be read to the end."; return nil; }
    struct stat ia, ib;
    stat(a.fileSystemRepresentation, &ia);
    stat(b.fileSystemRepresentation, &ib);
    NSMutableArray *rows = [NSMutableArray arrayWithArray:@[row(leaf(a), [NSString stringWithFormat:@"%lld bytes", (long long)ia.st_size]),
                                                            row(leaf(b), [NSString stringWithFormat:@"%lld bytes", (long long)ib.st_size])]];
    if (at >= 0) [rows addObject:row(@"First difference at byte", [NSString stringWithFormat:@"%lld", at])];
    return @{@"answer": at < 0 ? @"The files are identical" : @"The files are different", @"rows": rows};
}

#pragma mark - Folders

// Every file under a folder, never through a shortcut and never onto another disk.
// `unread` counts what the Mac would not show.
static BOOL walk(NSString *root, unsigned long long *unread, unsigned long long *links, NSString **why,
                 void (^see)(FTSENT *entry, NSString *relative)) {
    struct stat info;
    if (stat(root.fileSystemRepresentation, &info) != 0 || !S_ISDIR(info.st_mode)) { *why = [NSString stringWithFormat:@"\"%@\" is not a folder that can be found.", leaf(root)]; return NO; }
    if (access(root.fileSystemRepresentation, R_OK | X_OK) != 0) { *why = @"Your Mac does not allow this app to look in that folder."; return NO; }
    char *paths[] = {(char *)root.fileSystemRepresentation, NULL};
    FTS *tree = fts_open(paths, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR | FTS_XDEV, NULL);
    if (!tree) { *why = @"That folder could not be read."; return NO; }
    FTSENT *e;
    size_t skip = 0;
    while ((e = fts_read(tree))) {
        @autoreleasepool {
            if (e->fts_level == 0) { skip = strlen(e->fts_path); continue; }
            if (e->fts_info == FTS_DNR || e->fts_info == FTS_ERR || e->fts_info == FTS_NS) { (*unread)++; continue; }
            if (e->fts_info == FTS_SL || e->fts_info == FTS_SLNONE) { (*links)++; continue; }
            const char *rest = e->fts_path + skip;
            while (*rest == '/') rest++;
            NSString *relative = [NSString stringWithUTF8String:rest];
            if (!relative) { (*unread)++; continue; }
            see(e, relative);
        }
    }
    fts_close(tree);
    return YES;
}

static NSString *skipped(unsigned long long unread, unsigned long long links) {
    NSMutableArray *notes = [NSMutableArray array];
    if (unread) [notes addObject:[NSString stringWithFormat:@"%@ could not be read and %@ not counted.", said_count(unread, @"item"), unread == 1 ? @"is" : @"are"]];
    if (links) [notes addObject:[NSString stringWithFormat:@"%@ not followed.", said_count(links, @"shortcut")]];
    return [notes componentsJoinedByString:@" "];
}

@interface CbwSized : NSObject {
@public
    NSString *name;
    unsigned long long size, count;
}
@end
@implementation CbwSized
@end

static CbwSized *bucket(NSMutableDictionary<NSString *, CbwSized *> *all, NSString *name) {
    CbwSized *s = all[name];
    if (!s) { s = [CbwSized new]; s->name = name; all[name] = s; }
    return s;
}

static NSArray<CbwSized *> *biggest(NSArray<CbwSized *> *all) {
    return [all sortedArrayUsingComparator:^NSComparisonResult(CbwSized *a, CbwSized *b) {
        return a->size > b->size ? NSOrderedAscending : a->size < b->size ? NSOrderedDescending : [a->name compare:b->name];
    }];
}

static NSDictionary *folder(NSDictionary *args, NSString **why) {
    NSString *root = args[@"path"], *show = args[@"show"];
    NSArray *tops = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil];
    NSMutableDictionary<NSString *, CbwSized *> *top = [NSMutableDictionary dictionary], *kinds = [NSMutableDictionary dictionary];
    NSMutableArray<CbwSized *> *files = [NSMutableArray array];
    NSMutableArray<NSString *> *listing = [NSMutableArray array], *empty = [NSMutableArray array];
    __block unsigned long long total = 0, count = 0, folders = 0, seen_tops = 0;
    unsigned long long unread = 0, links = 0;
    if (!walk(root, &unread, &links, why, ^(FTSENT *e, NSString *relative) {
        NSString *first = relative.pathComponents.firstObject;
        if (e->fts_level == 1 && e->fts_info != FTS_DP) cbw_kit_progress(tops.count ? MIN(1, (double)seen_tops++ / tops.count) : 0);
        if (e->fts_info == FTS_D) {
            folders++;
            bucket(top, [first stringByAppendingString:@"/"]);
        } else if (e->fts_info == FTS_DP) {
            // Left behind with nothing in it that could be counted.
            NSArray *in_it = [NSFileManager.defaultManager contentsOfDirectoryAtPath:[root stringByAppendingPathComponent:relative] error:nil];
            if (in_it && (in_it.count == 0 || (in_it.count == 1 && [in_it[0] isEqualToString:@".DS_Store"]))) [empty addObject:relative];
        } else {
            unsigned long long size = (unsigned long long)e->fts_statp->st_size;
            count++;
            total += size;
            CbwSized *t = bucket(top, e->fts_level == 1 ? first : [first stringByAppendingString:@"/"]);
            t->size += size;
            t->count++;
            NSString *ending = relative.pathExtension.lowercaseString;
            CbwSized *k = bucket(kinds, ending.length ? [@"." stringByAppendingString:ending] : @"no ending");
            k->size += size;
            k->count++;
            CbwSized *f = [CbwSized new];
            f->name = relative;
            f->size = size;
            [files addObject:f];
        }
    })) return nil;
    NSMutableArray *rows = [NSMutableArray array];
    NSString *text = @"", *answer = said_size(total);
    NSString *note = skipped(unread, links);
    if ([show isEqualToString:@"Biggest files"]) {
        NSArray *sorted = biggest(files);
        for (NSUInteger i = 0; i < sorted.count && i < 30; i++) { CbwSized *f = sorted[i]; [rows addObject:row(f->name, said_size(f->size))]; }
    } else if ([show isEqualToString:@"Kinds of file"]) {
        for (CbwSized *k in biggest(kinds.allValues)) if (rows.count < 100) [rows addObject:row(k->name, [NSString stringWithFormat:@"%@, %@", said_count(k->count, @"file"), said_size(k->size)])];
        answer = said_count(count, @"file");
    } else if ([show isEqualToString:@"List of files"]) {
        [files sortUsingComparator:^NSComparisonResult(CbwSized *a, CbwSized *b) { return [a->name localizedStandardCompare:b->name]; }];
        for (CbwSized *f in files) { if (listing.count >= 5000) break; [listing addObject:f->name]; }
        text = [listing componentsJoinedByString:@"\n"];
        answer = said_count(count, @"file");
        if (files.count > 5000) note = [@"Only the first 5,000 names are listed. " stringByAppendingString:note];
    } else if ([show isEqualToString:@"Empty folders"]) {
        [empty sortUsingSelector:@selector(localizedStandardCompare:)];
        answer = empty.count ? said_count(empty.count, @"empty folder") : @"No empty folders";
        text = [[empty subarrayWithRange:NSMakeRange(0, MIN(empty.count, 2000))] componentsJoinedByString:@"\n"];
    } else {
        for (CbwSized *t in biggest(top.allValues)) if (rows.count < 30) [rows addObject:row(t->name, said_size(t->size))];
    }
    [rows addObject:row(@"Altogether", [NSString stringWithFormat:@"%@, %@, %@", said_count(count, @"file"), said_count(folders, @"folder"), said_size(total)])];
    return @{@"answer": answer, @"text": text, @"rows": rows, @"note": note};
}

static NSDictionary *duplicates(NSDictionary *args, NSString **why) {
    NSString *root = args[@"path"];
    NSMutableDictionary<NSNumber *, NSMutableArray<NSString *> *> *by_size = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *inodes = [NSMutableSet set];
    __block unsigned long long away = 0, looked = 0;
    __block NSString *package = nil;
    unsigned long long unread = 0, links = 0;
    if (!walk(root, &unread, &links, why, ^(FTSENT *e, NSString *relative) {
        // Apps and photo libraries repeat files on purpose, and hidden ones belong to programs.
        if (package && [relative hasPrefix:package]) return;
        if ([leaf(relative) hasPrefix:@"."]) {
            if (e->fts_info == FTS_D) package = [relative stringByAppendingString:@"/"];
            return;
        }
        if (e->fts_info == FTS_D) {
            NSNumber *is = nil;
            [[NSURL fileURLWithPath:[root stringByAppendingPathComponent:relative]] getResourceValue:&is forKey:NSURLIsPackageKey error:nil];
            if (is.boolValue) package = [relative stringByAppendingString:@"/"];
            return;
        }
        if (e->fts_info != FTS_F || e->fts_statp->st_size == 0) return;
        // Reading a file that is only in iCloud would download it.
        if (e->fts_statp->st_flags & SF_DATALESS) { away++; return; }
        NSString *same = [NSString stringWithFormat:@"%d:%llu", e->fts_statp->st_dev, e->fts_statp->st_ino];
        if ([inodes containsObject:same]) return;
        [inodes addObject:same];
        looked++;
        NSNumber *size = @(e->fts_statp->st_size);
        if (!by_size[size]) by_size[size] = [NSMutableArray array];
        [by_size[size] addObject:relative];
    })) return nil;
    unsigned long long to_read = 0;
    for (NSNumber *size in by_size) if (by_size[size].count > 1) to_read += size.unsignedLongLongValue * by_size[size].count;
    __block unsigned long long done = 0;
    NSMutableArray<NSDictionary *> *sets = [NSMutableArray array];
    for (NSNumber *size in by_size) {
        NSArray<NSString *> *same = by_size[size];
        if (same.count < 2) continue;
        NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *by_sum = [NSMutableDictionary dictionary];
        for (NSString *relative in same) {
            @autoreleasepool {
                NSString *sum = digest([root stringByAppendingPathComponent:relative], @"SHA-256", ULLONG_MAX, ^(unsigned long long n) { done += n; cbw_kit_progress((double)done / to_read); });
                if (!sum) { unread++; continue; }
                if (!by_sum[sum]) by_sum[sum] = [NSMutableArray array];
                [by_sum[sum] addObject:relative];
            }
        }
        for (NSArray *group in by_sum.allValues) if (group.count > 1)
            [sets addObject:@{@"names": [group sortedArrayUsingSelector:@selector(localizedStandardCompare:)], @"size": size, @"spare": @(size.unsignedLongLongValue * (group.count - 1))}];
    }
    [sets sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult by = [b[@"spare"] compare:a[@"spare"]];
        return by != NSOrderedSame ? by : [a[@"names"][0] compare:b[@"names"][0]];
    }];
    unsigned long long spare = 0, extra = 0, shown = 0;
    NSMutableString *text = [NSMutableString string];
    for (NSDictionary *set in sets) {
        spare += [set[@"spare"] unsignedLongLongValue];
        extra += [set[@"names"] count] - 1;
        if (shown++ < 500) [text appendFormat:@"%@ each:\n  %@\n\n", said_size([set[@"size"] unsignedLongLongValue]), [set[@"names"] componentsJoinedByString:@"\n  "]];
    }
    NSMutableArray *notes = [NSMutableArray arrayWithObject:@"Nothing was deleted or moved."];
    if (away) [notes addObject:[NSString stringWithFormat:@"%@ kept only in iCloud %@ left alone.", said_count(away, @"file"), away == 1 ? @"was" : @"were"]];
    if (sets.count > 500) [notes addObject:@"Only the 500 largest sets are listed."];
    [notes addObject:skipped(unread, links)];
    return @{@"answer": sets.count ? [NSString stringWithFormat:@"%@, %@ to spare", [NSString stringWithFormat:@"%llu extra %@", extra, extra == 1 ? @"copy" : @"copies"], said_size(spare)] : @"No duplicate files",
             @"text": text, @"rows": @[row(@"Files looked at", said_count(looked, @"file")), row(@"Sets of identical files", [NSString stringWithFormat:@"%lu", sets.count])],
             @"note": [[notes componentsJoinedByString:@" "] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]};
}

static NSDictionary *compare_folders(NSDictionary *args, NSString **why) {
    NSString *a = args[@"first"], *b = args[@"second"];
    NSMutableDictionary<NSString *, NSNumber *> *one = [NSMutableDictionary dictionary], *two = [NSMutableDictionary dictionary];
    unsigned long long unread = 0, links = 0;
    for (int side = 0; side < 2; side++) {
        NSMutableDictionary *into = side ? two : one;
        if (!walk(side ? b : a, &unread, &links, why, ^(FTSENT *e, NSString *relative) {
            if (e->fts_info == FTS_F && ![leaf(relative) isEqualToString:@".DS_Store"]) into[relative] = @(e->fts_statp->st_size);
        })) return nil;
    }
    NSMutableArray *lines = [NSMutableArray array];
    unsigned long long only_one = 0, only_two = 0, changed = 0, same = 0, done = 0;
    NSMutableSet *names = [NSMutableSet setWithArray:one.allKeys];
    [names addObjectsFromArray:two.allKeys];
    for (NSString *name in [names.allObjects sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        if (!two[name]) { only_one++; [lines addObject:[@"Only in the first: " stringByAppendingString:name]]; }
        else if (!one[name]) { only_two++; [lines addObject:[@"Only in the second: " stringByAppendingString:name]]; }
        else {
            NSString *ignored = nil;
            long long at = [one[name] isEqual:two[name]] ? first_difference([a stringByAppendingPathComponent:name], [b stringByAppendingPathComponent:name], &ignored) : 0;
            if (at == -2) unread++;
            else if (at >= 0) { changed++; [lines addObject:[@"Different: " stringByAppendingString:name]]; }
            else same++;
        }
        cbw_kit_progress((double)++done / names.count);
    }
    BOOL match = !only_one && !only_two && !changed && !unread;
    if (lines.count > 3000) [lines removeObjectsInRange:NSMakeRange(3000, lines.count - 3000)];
    return @{@"answer": match ? @"The folders hold the same files" : (only_one || only_two || changed) ? @"The folders are different" : @"Not everything could be compared",
             @"text": [lines componentsJoinedByString:@"\n"],
             @"rows": @[row(@"The same", said_count(same, @"file")), row(@"Different", said_count(changed, @"file")),
                        row(@"Only in the first", said_count(only_one, @"file")), row(@"Only in the second", said_count(only_two, @"file"))],
             @"note": skipped(unread, links)};
}

#pragma mark - Renamed copies

static NSDictionary *dates(NSDictionary *args, NSString **why) {
    NSMutableArray *out = [NSMutableArray array];
    NSDateFormatter *day = [NSDateFormatter new];
    day.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    day.dateFormat = @"yyyy-MM-dd";
    for (NSString *path in args[@"files"]) {
        struct stat info;
        if (stat(path.fileSystemRepresentation, &info) != 0 || !S_ISREG(info.st_mode)) {
            *why = [NSString stringWithFormat:@"\"%@\" is not a file that can be found. Choose files, not folders.", leaf(path)];
            return nil;
        }
        [out addObject:[day stringFromDate:[NSDate dateWithTimeIntervalSince1970:info.st_mtimespec.tv_sec]]];
    }
    return @{@"dates": out};
}

static NSDictionary *copies(NSDictionary *args, NSString **why) {
    NSArray<NSString *> *from = args[@"files"], *names = args[@"names"];
    NSString *folder = from.firstObject.stringByDeletingLastPathComponent;
    NSString *temp = cbw_kit_temp(folder, @"tmp");
    if (!temp || mkdir(temp.fileSystemRepresentation, 0755) != 0) { *why = @"A folder cannot be made next to those files. Copy them to another folder first."; return nil; }
    for (NSUInteger i = 0; i < from.count && i < names.count; i++) {
        BOOL done = NO;
        for (int n = 1; n < 10000 && !done; n++) {
            NSString *name = names[i];
            if (n > 1) {
                NSString *ending = name.pathExtension;
                name = [NSString stringWithFormat:@"%@ %d", name.stringByDeletingPathExtension, n];
                if (ending.length) name = [name stringByAppendingPathExtension:ending];
            }
            // Without "follow", a chosen shortcut would be copied as a shortcut.
            char real[PATH_MAX];
            if (!realpath(from[i].fileSystemRepresentation, real)) break;
            if (copyfile(real, [temp stringByAppendingPathComponent:name].fileSystemRepresentation, NULL, COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_EXCL) == 0) done = YES;
            else if (errno != EEXIST) break;
        }
        if (!done) { *why = [NSString stringWithFormat:@"\"%@\" could not be copied. Check that the disk is not full.", leaf(from[i])]; return nil; }
        cbw_kit_progress((double)(i + 1) / from.count);
    }
    NSString *made = cbw_kit_place(temp, folder, @"Renamed copies", @"");
    if (!made) { *why = @"The new folder could not be saved."; return nil; }
    return @{@"files": @[made]};
}

NSDictionary *cbw_kit_files(NSString *job, NSDictionary *args, NSString **why) {
    if ([job isEqualToString:@"zip"]) return zip(args, why);
    if ([job isEqualToString:@"ziplist"]) return zip_list(args, why);
    if ([job isEqualToString:@"unzip"]) return unzip(args, why);
    if ([job isEqualToString:@"read"]) return read_text(args, why);
    if ([job isEqualToString:@"save"]) return save_text(args, why);
    if ([job isEqualToString:@"info"]) return file_info(args, why);
    if ([job isEqualToString:@"hex"]) return hex(args, why);
    if ([job isEqualToString:@"hash"]) return fingerprint(args, why);
    if ([job isEqualToString:@"compare"]) return compare(args, why);
    if ([job isEqualToString:@"folder"]) return folder(args, why);
    if ([job isEqualToString:@"duplicates"]) return duplicates(args, why);
    if ([job isEqualToString:@"folders"]) return compare_folders(args, why);
    if ([job isEqualToString:@"dates"]) return dates(args, why);
    if ([job isEqualToString:@"copies"]) return copies(args, why);
    *why = @"This tool is missing.";
    return nil;
}
