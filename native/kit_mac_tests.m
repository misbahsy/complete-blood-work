// The parts every tool shares. Run from the project folder:
// clang -fobjc-arc -Wall -Wextra -fsanitize=address,undefined -Inative native/kit_mac_tests.m native/kit*_mac.m -framework AppKit -framework PDFKit -framework Quartz -framework AVFoundation -framework ImageIO -framework UniformTypeIdentifiers -framework CoreImage -framework Vision -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework QuartzCore -framework AudioToolbox -framework Accelerate -framework CoreText -framework Speech -framework Security -o build/kit_tests && build/kit_tests
#include "kit_mac.h"
#include "shell_mac.h"
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAILED line %d: %s\n", __LINE__, #x); return 1; } } while (0)

void cbw_shell_send_event(uint8_t byte) { (void)byte; }

static int dial(in_port_t port) {
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = port, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    int s = socket(AF_INET, SOCK_STREAM, 0), error = connect(s, (struct sockaddr *)&a, sizeof a) ? errno : 0;
    close(s);
    return error;
}

static NSDictionary *job(NSString *name, NSDictionary *args) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:args options:0 error:nil], *id = [name dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *reply = [NSMutableData dataWithLength:cbw_kit_call(id.bytes, id.length, json.bytes, json.length)];
    cbw_kit_take(reply.mutableBytes, reply.length);
    return [NSJSONSerialization JSONObjectWithData:reply options:0 error:nil];
}

// Takes one request and gives this reply. What was asked ends up in `heard`.
static void answer_once(int server, const char *reply, NSMutableData *heard) {
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        int s = accept(server, NULL, NULL);
        heard.length = 8192;
        ssize_t n = read(s, heard.mutableBytes, heard.length);
        heard.length = n > 0 ? (NSUInteger)n : 0;
        write(s, reply, strlen(reply));
        close(s);
    });
}

int main(void) {
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof a;
    int server = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(!bind(server, (struct sockaddr *)&a, len) && !listen(server, 4) && !getsockname(server, (struct sockaddr *)&a, &len));

    // Nothing is sent without encryption, except on this Mac.
    for (NSString *url in @[@"http://example.com/v1", @"http://127.0.0.1.example.com", @"http://192.168.1.5:4000", @"ftp://localhost", @"https://me:pw@example.com", @"nonsense"])
        CHECK([job(@"ai.send", @{@"url": url})[@"error"] hasPrefix:@"The address has to start with https"]);

    // A key goes to its own address and nowhere else, not even where that address points to.
    NSString *here = [NSString stringWithFormat:@"http://127.0.0.1:%d", ntohs(a.sin_port)], *path = [here stringByAppendingString:@"/v1/models"];
    const char *moved = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    CHECK(!job(@"ai.save-key", @{@"url": here, @"key": @"test-key-123"})[@"error"]);
    NSMutableData *heard = [NSMutableData data];
    answer_once(server, moved, heard);
    NSDictionary *got = job(@"ai.send", @{@"url": path, @"auth": @"Authorization", @"seconds": @5});
    BOOL sent = [[[NSString alloc] initWithData:heard encoding:NSUTF8StringEncoding] containsString:@"Bearer test-key-123"];
    NSString *other = [here stringByReplacingOccurrencesOfString:@"127.0.0.1" withString:@"localhost"];
    answer_once(server, moved, heard);
    job(@"ai.send", @{@"url": other, @"auth": @"Authorization", @"seconds": @5});
    BOOL leaked = [[[NSString alloc] initWithData:heard encoding:NSUTF8StringEncoding] containsString:@"test-key"];
    CHECK(!job(@"ai.save-key", @{@"url": here, @"key": @""})[@"error"]);
    CHECK([got[@"status"] isEqual:@302] && sent && !leaked && heard.length);

    // Once a tool runs, macOS refuses every connection.
    CHECK(dial(a.sin_port) == 0);
    CHECK(cbw_kit_offline() == 1);
    CHECK(dial(a.sin_port) == EPERM);
    CHECK(cbw_kit_offline() == 0);
    puts("ok");
    return 0;
}
