// Loopback-only peer for QEMU's user network. Serve a fixed set of replies.
#define _POSIX_C_SOURCE 200809L
#include <arpa/inet.h>
#include <err.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static unsigned char payload[32773];

static int send_all(int fd, const void *data, size_t count)
{
    const unsigned char *p = data;
    while (count) {
        ssize_t n = send(fd, p, count, 0);
        if (n <= 0)
            return 0; // A cancelled or rejected transfer may close immediately.
        p += n;
        count -= n;
    }
    return 1;
}

#define reply(fd, text) send_all(fd, text, sizeof(text) - 1)
#define OK "HTTP/1.1 200 OK\r\n"

static void serve(int fd, unsigned port)
{
    char request[2048] = {0}, path[1024], host[64];
    size_t used = 0;
    while (!strstr(request, "\r\n\r\n")) {
        ssize_t n = recv(fd, request + used, sizeof(request) - 1 - used, 0);
        if (n <= 0)
            return;
        used += n;
    }
    snprintf(host, sizeof(host), "\r\nHost: 10.0.2.2:%u\r\n", port);
    if (sscanf(request, "GET %1023s", path) != 1 || !strstr(request, " HTTP/1.1\r\n") ||
        !strstr(request, host) || !strstr(request, "\r\nConnection: close\r\n"))
        errx(1, "Invalid GET or Host header");

    if (!strcmp(path, "/data?x=1")) {
        reply(fd, OK "cOnTeNt-LeNgTh:\t32773 \r\n\r\n");
        send_all(fd, payload, sizeof(payload));
    } else if (!strcmp(path, "/chunks")) {
        reply(fd, "HTTP/1.1 103 Early Hints\r\nLink: </next>\r\n\r\n"
                  OK "Transfer-Encoding: Chunked\r\n\r\n1;first=yes\r\n");
        send_all(fd, payload, 1);
        reply(fd, "\r\n7ff\r\n");
        send_all(fd, payload + 1, 2047);
        reply(fd, "\r\n7805\r\n");
        send_all(fd, payload + 2048, sizeof(payload) - 2048);
        reply(fd, "\r\n0\r\nX-Complete: yes\r\n\r\n");
    } else if (!strcmp(path, "/")) {
        reply(fd, "HTTP/1.0 200 OK\r\n\r\n");
        send_all(fd, payload, sizeof(payload));
    } else if (!strcmp(path, "/empty")) {
        reply(fd, OK "Content-Length: 0\r\n\r\n");
    } else if (!strcmp(path, "/aligned")) {
        reply(fd, OK "Content-Length: 1536\r\n\r\n");
        send_all(fd, payload, 1536);
    } else if (!strcmp(path, "/short") || !strcmp(path, "/cancel") || !strcmp(path, "/stall")) {
        reply(fd, OK "Content-Length: 32773\r\n\r\n");
        send_all(fd, payload, 6144);
        if (strcmp(path, "/short")) {
            puts(path);
            fflush(stdout);
            struct pollfd wait = { .fd = fd, .events = POLLIN };
            poll(&wait, 1, 18000);
        }
    } else if (!strcmp(path, "/conflict")) {
        reply(fd, OK "Content-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n");
    } else if (!strcmp(path, "/invalid")) {
        reply(fd, OK "Transfer-Encoding: chunked\r\n\r\nffffg\r\n");
    } else if (!strcmp(path, "/cut")) {
        reply(fd, OK "Transfer-Encoding: chunked\r\n\r\n3\r\nxyz\r\n0\r\n");
    } else if (!strcmp(path, "/too-large")) {
        reply(fd, OK "Content-Length: 18446744073709551617\r\n\r\n");
    } else if (!strcmp(path, "/long")) {
        unsigned char field[4100];
        memset(field, 'x', sizeof(field));
        reply(fd, OK "Header: ");
        send_all(fd, field, sizeof(field));
        reply(fd, "\r\n\r\n");
    } else if (!strcmp(path, "/encoding")) {
        reply(fd, OK "Content-Encoding: gzip\r\n\r\n");
    } else {
        reply(fd, "HTTP/1.1 404 Missing\r\nContent-Length: 2\r\n\r\nno");
    }
}

int main(int argc, char **argv)
{
    if (argc != 2)
        errx(1, "Specify a payload file");
    FILE *f = fopen(argv[1], "rb");
    if (!f || fread(payload, 1, sizeof(payload), f) != sizeof(payload))
        errx(1, "Cannot read test payload");
    fclose(f);
    signal(SIGPIPE, SIG_IGN);
    struct sockaddr_in local = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t len = sizeof(local);
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0 || bind(listener, (struct sockaddr *)&local, len) ||
        getsockname(listener, (struct sockaddr *)&local, &len) || listen(listener, 8))
        err(1, "listener");
    unsigned port = ntohs(local.sin_port);
    printf("%u\n", port);
    fflush(stdout);
    for (;;) {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0)
            err(1, "accept");
        int enabled = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled));
        serve(fd, port);
        close(fd);
    }
}
