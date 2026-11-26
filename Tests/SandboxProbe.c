#include <arpa/inet.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

// The probe uses only numeric loopback and a fixed synthetic marker. No DNS or
// network interface outside this machine is involved.
int main(int argc, char **argv) {
    if (argc != 4) return 2;
    int port = atoi(argv[1]);
    int stream = strcmp(argv[2], "tcp") == 0;
    int expect_denial = strcmp(argv[3], "deny") == 0;
    if (port < 1 || port > 65535) return 2;

    struct sockaddr_in local = {0};
    local.sin_len = sizeof(local);
    local.sin_family = AF_INET;
    local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    local.sin_port = htons((unsigned short)port);
    int fd = socket(AF_INET, stream ? SOCK_STREAM : SOCK_DGRAM, 0);
    int result = fd;
    if (fd >= 0) {
        result = connect(fd, (const struct sockaddr *)&local, sizeof(local));
        if (result == 0) {
            const char marker[] = "sortie-synthetic";
            result = (int)send(fd, marker, sizeof(marker)-1, 0);
        }
    }
    int failure = errno;
    if (fd >= 0) close(fd);
    if (expect_denial && result < 0 && (failure == EPERM || failure == EACCES)) return 0;
    if (!expect_denial && result > 0) return 0;
    fprintf(stderr, "Unexpected %s result %d (errno %d)\n", argv[2], result, result < 0 ? failure : 0);
    return 1;
}
