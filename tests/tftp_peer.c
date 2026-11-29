// Loopback TFTP test peer with scripted packet loss, duplicates and wrong ports.
#define _GNU_SOURCE

#include <arpa/inet.h>
#include <err.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

enum { RRQ = 1, WRQ, DATA, ACK, ERROR };
enum { HEADER_SIZE = 4, BLOCK_SIZE = 512, PACKET_SIZE = HEADER_SIZE + BLOCK_SIZE };

struct transfer {
    int fd;
    struct sockaddr_in client;
    unsigned int block;
    unsigned char payload[BLOCK_SIZE];
    size_t size;
};

static FILE *open_file(const char *name, const char *mode)
{
    FILE *file = fopen(name, mode);
    if (!file)
        err(1, "%s", name);
    return file;
}

static void close_file(FILE *file)
{
    if (fclose(file) == EOF)
        err(1, "fclose");
}

static int udp_socket(bool timed)
{
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0)
        err(1, "socket");

    struct sockaddr_in loopback = {
        .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    if (bind(fd, (struct sockaddr *)&loopback, sizeof(loopback)) < 0)
        err(1, "bind");

    struct timeval timeout = { .tv_sec = 8 };
    if (timed && setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) < 0)
        err(1, "SO_RCVTIMEO");
    return fd;
}

static size_t receive(int fd, struct sockaddr_in *sender,
                      unsigned char data[PACKET_SIZE], int64_t *timestamp)
{
    union {
        struct cmsghdr align;
        unsigned char bytes[CMSG_SPACE(sizeof(struct timespec))];
    } control;
    struct iovec iov = { .iov_base = data, .iov_len = PACKET_SIZE };
    struct msghdr message = {
        .msg_name = sender,
        .msg_namelen = sizeof(*sender),
        .msg_iov = &iov,
        .msg_iovlen = 1,
        .msg_control = control.bytes,
        .msg_controllen = sizeof(control.bytes),
    };

    ssize_t length = recvmsg(fd, &message, 0);
    if (length < 0)
        err(1, "recvmsg");
    if (message.msg_flags & (MSG_TRUNC | MSG_CTRUNC))
        errx(1, "Truncated TFTP packet or timestamp");
    if (!timestamp)
        return length;

    for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&message); cmsg;
         cmsg = CMSG_NXTHDR(&message, cmsg)) {
        if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_TIMESTAMPNS &&
            cmsg->cmsg_len == CMSG_LEN(sizeof(struct timespec))) {
            struct timespec arrival;
            memcpy(&arrival, CMSG_DATA(cmsg), sizeof(arrival));
            *timestamp = (int64_t)arrival.tv_sec * 1000000000 + arrival.tv_nsec;
            return length;
        }
    }
    errx(1, "Missing kernel timestamp for TFTP DATA");
}

static size_t receive_reply(const struct transfer *transfer,
                            unsigned char data[PACKET_SIZE], int64_t *timestamp)
{
    struct sockaddr_in sender;
    size_t length = receive(transfer->fd, &sender, data, timestamp);
    if (sender.sin_addr.s_addr != transfer->client.sin_addr.s_addr ||
        sender.sin_port != transfer->client.sin_port)
        errx(1, "Unexpected TFTP client");
    return length;
}

static void send_packet(const struct transfer *transfer, int opcode, unsigned int block,
                        const void *payload, size_t size)
{
    unsigned char data[PACKET_SIZE] = { 0, opcode, block >> 8, block };
    if (size)
        memcpy(data + HEADER_SIZE, payload, size);
    if (sendto(transfer->fd, data, HEADER_SIZE + size, 0,
               (const struct sockaddr *)&transfer->client, sizeof(transfer->client)) < 0)
        err(1, "sendto");
}

static bool matches(const unsigned char *data, size_t size, int opcode, unsigned int block)
{
    return size >= HEADER_SIZE && data[0] == 0 && data[1] == opcode &&
           data[2] == block >> 8 && data[3] == (block & 0xff);
}

static void expect_reply(const struct transfer *transfer, int opcode, unsigned int block)
{
    unsigned char data[PACKET_SIZE];
    size_t size = receive_reply(transfer, data, NULL);
    if (!matches(data, size, opcode, block) || (opcode == ACK && size != HEADER_SIZE))
        errx(1, "Expected opcode %d and block or error code %u", opcode, block);
}

static void send_data(const struct transfer *transfer, unsigned int block,
                      const void *payload, size_t size)
{
    send_packet(transfer, DATA, block, payload, size);
    expect_reply(transfer, ACK, block);
}

static void abort_after_packet(struct transfer *transfer, bool upload_request)
{
    unsigned char ack[] = { 0, ACK, 0, 0 };
    unsigned char data[] = { 0, DATA, 0, 1, 'x' };
    unsigned char error[] = "\0\5\0\0server aborted";
    struct iovec packets[] = {
        { .iov_base = upload_request ? ack : data,
          .iov_len = upload_request ? sizeof(ack) : sizeof(data) },
        { .iov_base = error, .iov_len = sizeof(error) },
    };
    struct mmsghdr messages[2] = {0};
    for (size_t i = 0; i < 2; ++i) {
        messages[i].msg_hdr.msg_name = &transfer->client;
        messages[i].msg_hdr.msg_namelen = sizeof(transfer->client);
        messages[i].msg_hdr.msg_iov = &packets[i];
        messages[i].msg_hdr.msg_iovlen = 1;
    }
    if (sendmmsg(transfer->fd, messages, 2, 0) != 2)
        err(1, "sendmmsg");

    struct pollfd reply = { .fd = transfer->fd, .events = POLLIN };
    int ready = poll(&reply, 1, 250);
    if (ready < 0)
        err(1, "poll");
    if (ready > 0)
        errx(1, "Guest continued a TFTP transfer after server ERROR");
    close_file(open_file(upload_request ? "abort-upload.checked" : "abort-download.checked", "w"));
}

static void download(struct transfer *transfer, const char *name)
{
    if (strcmp(name, "missing") == 0) {
        const char message[] = "File not found\x1b";
        send_packet(transfer, ERROR, 1, message, sizeof(message));
        return;
    }
    if (strcmp(name, "cancel") == 0 || strcmp(name, "timeout") == 0) {
        unsigned char payload[BLOCK_SIZE];
        memset(payload, 'x', sizeof(payload));
        send_data(transfer, 1, payload, sizeof(payload));
        if (strcmp(name, "cancel") == 0)
            close_file(open_file("cancel.ready", "w"));
        return;
    }
    if (strcmp(name, "no-space") == 0) {
        const char payload[] = "contents";
        send_packet(transfer, DATA, 1, payload, sizeof(payload) - 1);
        expect_reply(transfer, ERROR, 3);
        close_file(open_file("error-received", "w"));
        return;
    }
    if (strcmp(name, "disk-fault") == 0) {
        const char payload[] = "replacement";
        send_packet(transfer, DATA, 1, payload, sizeof(payload) - 1);
        expect_reply(transfer, ERROR, 0);
        close_file(open_file("error-received", "w"));
        return;
    }

    FILE *file = open_file(name, "rb");
    for (transfer->block = 1;; ++transfer->block) {
        transfer->size = fread(transfer->payload, 1, BLOCK_SIZE, file);
        if (ferror(file))
            err(1, "%s", name);
        bool final = transfer->size < BLOCK_SIZE;

        if (final && strcmp(name, "oversize") == 0) {
            send_packet(transfer, DATA, transfer->block, transfer->payload, transfer->size);
            expect_reply(transfer, ERROR, 3);
            break;
        }
        if (transfer->block == 2 &&
            (strcmp(name, "limit") == 0 || strcmp(name, "disk-large") == 0)) {
            unsigned char duplicate[BLOCK_SIZE];
            memset(duplicate, 'z', sizeof(duplicate));
            send_data(transfer, 1, duplicate, sizeof(duplicate));

            struct transfer stray = { .fd = udp_socket(true), .client = transfer->client };
            const char payload[] = "wrong transfer port";
            send_packet(&stray, DATA, 2, payload, sizeof(payload) - 1);
            expect_reply(&stray, ERROR, 5);
            close(stray.fd);
        }

        if (strcmp(name, "disk-full") == 0) {
            unsigned char reply[PACKET_SIZE];
            send_packet(transfer, DATA, transfer->block, transfer->payload, transfer->size);
            size_t length = receive_reply(transfer, reply, NULL);
            if (matches(reply, length, ERROR, 3)) {
                close_file(open_file("error-received", "w"));
                break;
            }
            if (final || !matches(reply, length, ACK, transfer->block))
                errx(1, "Expected disk-full ERROR 3 or an intermediate ACK");
        } else {
            send_data(transfer, transfer->block, transfer->payload, transfer->size);
        }
        if (final)
            break;
    }
    close_file(file);
}

static void upload(const struct transfer *transfer, const char *name)
{
    int enabled = 1;
    if (setsockopt(transfer->fd, SOL_SOCKET, SO_TIMESTAMPNS, &enabled, sizeof(enabled)) < 0)
        err(1, "SO_TIMESTAMPNS");

    FILE *file = open_file(name, "wb");
    send_packet(transfer, ACK, 0, NULL, 0);
    for (unsigned int block = 1;; ++block) {
        unsigned char data[PACKET_SIZE];
        int64_t arrived_ns;
        size_t size = receive_reply(transfer, data, &arrived_ns);
        if (!matches(data, size, DATA, block))
            errx(1, "%s: expected DATA %u", name, block);

        if (block == 1 && size == PACKET_SIZE &&
            (strcmp(name, "ram back") == 0 || strcmp(name, "disk-back") == 0)) {
            // Drop ACK 1 and send duplicate ACK 0. The guest should retry on its timer.
            send_packet(transfer, ACK, 0, NULL, 0);
            unsigned char retry[PACKET_SIZE];
            int64_t retried_ns;
            if (receive_reply(transfer, retry, &retried_ns) != size ||
                memcmp(retry, data, size) != 0)
                errx(1, "Expected a byte-for-byte retry of DATA 1");
            // Kernel arrival timestamps exclude delays in scheduling this process.
            int64_t elapsed_ns = retried_ns - arrived_ns;
            if (elapsed_ns < 500000000)
                errx(1, "Premature DATA retry after %lld ns", (long long)elapsed_ns);
        }

        size_t payload_size = size - HEADER_SIZE;
        if (fwrite(data + HEADER_SIZE, 1, payload_size, file) != payload_size)
            err(1, "%s", name);
        bool final = size < PACKET_SIZE;
        if (final)
            close_file(file);
        send_packet(transfer, ACK, block, NULL, 0);
        if (final)
            return;
    }
}

static bool allowed_name(const char *name, unsigned char opcode)
{
    static const char *const downloads[] = {
        "limit", "oversize", "empty", "test data", "missing", "cancel", "timeout", "no-space",
        "disk-large", "disk-full", "disk-fault", "abort-download",
    };
    static const char *const uploads[] = {
        "hello-back", "hello-edited-back", "follow-edited-back", "limit-back",
        "ram-back", "ram back", "empty-back", "disk-back", "abort-upload",
    };
    const char *const *names = opcode == RRQ ? downloads : uploads;
    size_t count = opcode == RRQ ? sizeof(downloads) / sizeof(*downloads)
                                 : sizeof(uploads) / sizeof(*uploads);
    for (size_t i = 0; i < count; ++i) {
        if (strcmp(name, names[i]) == 0)
            return true;
    }
    return false;
}

static void publish_port(int listener)
{
    struct sockaddr_in address;
    socklen_t length = sizeof(address);
    if (getsockname(listener, (struct sockaddr *)&address, &length) < 0)
        err(1, "getsockname");
    FILE *file = open_file("port.new", "w");
    if (fprintf(file, "%u\n", ntohs(address.sin_port)) < 0)
        err(1, "write port");
    close_file(file);
    if (rename("port.new", "port") < 0)
        err(1, "rename port");
}

int main(int argc, char **argv)
{
    if (argc != 2)
        errx(1, "Usage: tftp-peer DIRECTORY");
    if (chdir(argv[1]) < 0)
        err(1, "%s", argv[1]);

    int listener = udp_socket(false);
    struct transfer first = { .fd = udp_socket(true) };
    struct transfer second = { .fd = udp_socket(true) };
    bool dropped_hello = false;
    publish_port(listener);

    for (;;) {
        unsigned char request[PACKET_SIZE];
        struct sockaddr_in client;
        size_t size = receive(listener, &client, request, NULL);
        if (size < HEADER_SIZE || request[0] != 0 ||
            (request[1] != RRQ && request[1] != WRQ))
            errx(1, "Expected a TFTP request");

        unsigned char opcode = request[1];
        const char *name = (const char *)request + 2;
        const char *mode = memchr(name, 0, size - 2);
        if (!mode || request + size - (const unsigned char *)(mode + 1) != sizeof("octet") ||
            memcmp(mode + 1, "octet", sizeof("octet")) != 0)
            errx(1, "Expected a TFTP request in octet mode");

        if (opcode == RRQ && strcmp(name, "hello") == 0 && !dropped_hello) {
            dropped_hello = true;
            continue;
        }
        if (opcode == RRQ && (strcmp(name, "hello") == 0 || strcmp(name, "follow") == 0)) {
            struct transfer *transfer = strcmp(name, "hello") == 0 ? &first : &second;
            transfer->client = client;
            download(transfer, name);
            continue;
        }

        if (!allowed_name(name, opcode))
            errx(1, "Unexpected TFTP request for %s", name);
        struct transfer transfer = { .fd = udp_socket(true), .client = client };
        if (strcmp(name, "abort-download") == 0 || strcmp(name, "abort-upload") == 0) {
            abort_after_packet(&transfer, opcode == WRQ);
        } else if (opcode == RRQ) {
            download(&transfer, name);
        } else {
            if (strcmp(name, "hello-edited-back") == 0) {
                // Both transfers completed. Replay final DATA in reverse order.
                if (!first.block || !second.block)
                    errx(1, "Missing completed downloads for final ACK replay");
                send_data(&second, second.block, second.payload, second.size);
                send_data(&first, first.block, first.payload, first.size);
            }
            upload(&transfer, name);
        }
        close(transfer.fd);
    }
}
