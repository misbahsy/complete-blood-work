// The parts every tool shares. Run from the project folder:
// clang -fobjc-arc -Wall -Wextra -fsanitize=address,undefined -Inative native/kit_mac_tests.m native/kit*_mac.m -framework AppKit -framework PDFKit -framework Quartz -framework AVFoundation -framework ImageIO -framework UniformTypeIdentifiers -framework CoreImage -framework Vision -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework QuartzCore -framework AudioToolbox -framework Accelerate -framework CoreText -framework Speech -o build/kit_tests && build/kit_tests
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

int main(void) {
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof a;
    int server = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(!bind(server, (struct sockaddr *)&a, len) && !listen(server, 4) && !getsockname(server, (struct sockaddr *)&a, &len));

    // Once a tool runs, macOS refuses every connection.
    CHECK(dial(a.sin_port) == 0);
    CHECK(cbw_kit_offline() == 1);
    CHECK(dial(a.sin_port) == EPERM);
    CHECK(cbw_kit_offline() == 0);
    puts("ok");
    return 0;
}
