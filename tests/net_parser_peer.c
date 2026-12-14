#define _DEFAULT_SOURCE
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <stddef.h>

const unsigned char net_mac[] = {0x52, 0x54, 0, 0x12, 0x34, 0x56};
const char interrupted_text[] = "";
unsigned char parser_tx[1514];
size_t parser_tx_length;

long net_tx_submit(const unsigned char *frame, size_t length)
{
    if (length > sizeof(parser_tx) || parser_tx_length)
        __builtin_trap();
    for (size_t i = 0; i < length; ++i)
        parser_tx[i] = frame[i];
    parser_tx_length = length;
    return 0;
}

/* The receive harness enters the frame parser directly. An unexpected
 * trip through a kernel service fails instead of masking the call. */
#define UNEXPECTED(name) void name(void) { __builtin_trap(); }
UNEXPECTED(acpi_power_poll)
UNEXPECTED(console_cancel_begin)
UNEXPECTED(console_cancel_check)
UNEXPECTED(console_cancel_pending)
UNEXPECTED(console_putc)
UNEXPECTED(console_write_cstr)
UNEXPECTED(copy_operand)
UNEXPECTED(jobs_checkpoint)
UNEXPECTED(jobs_cpu_checkpoint)
UNEXPECTED(jobs_drain_io)
UNEXPECTED(net_init)
UNEXPECTED(net_irq_disable)
UNEXPECTED(net_irq_enable)
UNEXPECTED(net_irq_rearm)
UNEXPECTED(net_rx_boundary)
UNEXPECTED(net_rx_poll)
UNEXPECTED(net_rx_recycle)
UNEXPECTED(net_timer)
UNEXPECTED(net_tx_complete)
UNEXPECTED(parse_lba)
UNEXPECTED(scheduler_bsp_idle)
UNEXPECTED(scheduler_bsp_idle_no_io)
UNEXPECTED(str_eq)
UNEXPECTED(timer_ns)
UNEXPECTED(vfs_transfer_abort)
UNEXPECTED(vfs_transfer_append)
UNEXPECTED(vfs_transfer_begin)
UNEXPECTED(vfs_transfer_commit)
UNEXPECTED(vfs_transfer_no_space)
UNEXPECTED(vfs_transfer_open)
UNEXPECTED(vfs_transfer_read)
UNEXPECTED(write_u64)

extern void parser_icmp(const void *frame, unsigned length);
extern uint32_t parser_dhcp(const void *frame, unsigned length, uint32_t selected_server);

enum {
    ETHERNET = 14, IPV4 = 20, UDP = 8, BOOTP = 240,
    UDP_OFF = ETHERNET + IPV4, BOOTP_OFF = UDP_OFF + UDP,
    STATION_IP = 0x0302010a, PEER_IP = 0x0102010a,
};

static const uint8_t peer_mac[] = {2, 0, 0, 0, 0, 1};
static const uint8_t peer_ip[] = {10, 1, 2, 1};
static const uint8_t station_ip[] = {10, 1, 2, 3};
static const uint8_t broadcast_mac[] = {255, 255, 255, 255, 255, 255};
static const uint8_t broadcast_ip[] = {255, 255, 255, 255};
static const uint8_t offer[] = {
    53, 1, 2, 54, 4, 10, 1, 2, 1, 51, 4, 0, 0, 2, 88, 1, 4, 255, 255, 255, 0, 255,
};

struct frame {
    uint8_t bytes[512];
    unsigned length;
};

static uint8_t *guard_page;
static size_t page_size;

static const void *guarded(const struct frame *frame)
{
    assert(frame->length <= page_size);
    uint8_t *start = guard_page - frame->length;
    memcpy(start, frame->bytes, frame->length);
    parser_tx_length = 0;
    return start;
}

static void put_be16(uint8_t *bytes, uint16_t value)
{
    bytes[0] = value >> 8;
    bytes[1] = value & 0xff;
}

static uint16_t checksum(const uint8_t *bytes, size_t length)
{
    uint32_t sum = 0;
    while (length >= 2) {
        sum += ((unsigned)bytes[0] << 8) | bytes[1];
        bytes += 2;
        length -= 2;
    }
    if (length)
        sum += (unsigned)bytes[0] << 8;
    while (sum >> 16)
        sum = (sum & 0xffff) + (sum >> 16);
    return (uint16_t)~sum;
}

static void update_ip_checksum(struct frame *frame, unsigned header_size)
{
    uint8_t *ip = frame->bytes + ETHERNET;
    put_be16(ip + 10, 0);
    put_be16(ip + 10, checksum(ip, header_size));
}

static struct frame ipv4(unsigned protocol, unsigned ip_options, unsigned payload)
{
    struct frame frame = {0};
    frame.length = ETHERNET + IPV4 + ip_options + payload;
    assert(frame.length <= sizeof(frame.bytes));
    memcpy(frame.bytes, net_mac, sizeof(net_mac));
    memcpy(frame.bytes + 6, peer_mac, sizeof(peer_mac));
    put_be16(frame.bytes + 12, 0x0800);
    uint8_t *ip = frame.bytes + ETHERNET;
    ip[0] = 0x45 + ip_options / 4;
    put_be16(ip + 2, IPV4 + ip_options + payload);
    ip[8] = 64;
    ip[9] = protocol;
    memcpy(ip + 12, peer_ip, sizeof(peer_ip));
    memcpy(ip + 16, station_ip, sizeof(station_ip));
    return frame;
}

static struct frame echo(unsigned ip_options, const char *data)
{
    unsigned icmp_size = 8 + strlen(data);
    struct frame frame = ipv4(1, ip_options, icmp_size);
    if (ip_options)
        memcpy(frame.bytes + UDP_OFF, "\001\001\000\000", 4);
    uint8_t *icmp = frame.bytes + UDP_OFF + ip_options;
    memcpy(icmp, "\010\000\000\000\022\064\000\001", 8);
    memcpy(icmp + 8, data, icmp_size - 8);
    put_be16(icmp + 2, checksum(icmp, icmp_size));
    update_ip_checksum(&frame, IPV4 + ip_options);
    return frame;
}

static struct frame dhcp(const uint8_t *options, size_t options_size)
{
    unsigned udp_size = UDP + BOOTP + options_size;
    struct frame frame = ipv4(17, 0, udp_size);
    memcpy(frame.bytes, broadcast_mac, sizeof(broadcast_mac));
    memcpy(frame.bytes + ETHERNET + 16, broadcast_ip, sizeof(broadcast_ip));
    uint8_t *udp = frame.bytes + UDP_OFF;
    put_be16(udp, 67);
    put_be16(udp + 2, 68);
    put_be16(udp + 4, udp_size);
    uint8_t *bootp = frame.bytes + BOOTP_OFF;
    memcpy(bootp, "\002\001\006", 3);
    memcpy(bootp + 4, "\022\064\126\170", 4);
    memcpy(bootp + 16, station_ip, sizeof(station_ip));
    memcpy(bootp + 28, net_mac, sizeof(net_mac));
    memcpy(bootp + 236, "\143\202\123\143", 4);
    memcpy(bootp + BOOTP, options, options_size);
    update_ip_checksum(&frame, IPV4);
    return frame;
}

static void receive_echo(const struct frame *frame)
{
    parser_icmp(guarded(frame), frame->length);
}

static uint32_t receive_dhcp(const struct frame *frame, uint32_t selected)
{
    uint32_t candidate = parser_dhcp(guarded(frame), frame->length, selected);
    assert(parser_tx_length == 0);
    return candidate;
}

static void test_echo(void)
{
    for (unsigned options = 0; options <= 4; options += 4) {
        struct frame request = echo(options, "abcde");
        memset(request.bytes + request.length, 0xff, 16);
        request.length += 16;
        receive_echo(&request);
        assert(parser_tx_length == UDP_OFF + 13);
        assert(!memcmp(parser_tx, peer_mac, sizeof(peer_mac)));
        assert(!memcmp(parser_tx + 6, net_mac, sizeof(net_mac)));
        assert(parser_tx[12] == 8 && parser_tx[13] == 0);
        assert(!memcmp(parser_tx + ETHERNET + 12, station_ip, sizeof(station_ip)));
        assert(!memcmp(parser_tx + ETHERNET + 16, peer_ip, sizeof(peer_ip)));
        assert(checksum(parser_tx + ETHERNET, IPV4) == 0);
        assert(parser_tx[UDP_OFF] == 0 && parser_tx[UDP_OFF + 1] == 0);
        assert(!memcmp(parser_tx + UDP_OFF + 4, request.bytes + UDP_OFF + options + 4, 9));
        assert(checksum(parser_tx + UDP_OFF, 13) == 0);
    }
}

static void test_truncation(void)
{
    struct frame icmp = echo(0, "odd");
    struct frame bootp = dhcp(offer, sizeof(offer));
    for (unsigned length = icmp.length; length > 0;) {
        icmp.length = --length;
        receive_echo(&icmp);
        assert(parser_tx_length == 0);
    }
    for (unsigned length = bootp.length; length > 0;) {
        bootp.length = --length;
        assert(receive_dhcp(&bootp, 0) == 0);
    }
}

static void test_header_validation(void)
{
    const struct { unsigned offset; uint16_t value; } ipv4_cases[] = {
        {ETHERNET, 0x4400}, {ETHERNET, 0x6500},      /* IHL and version. */
        {ETHERNET + 2, 19}, {ETHERNET + 2, 1499},   /* Total length. */
        {ETHERNET + 8, 1},                          /* Zero TTL, ICMP. */
        {ETHERNET + 6, 0x2000}, {ETHERNET + 6, 1},  /* Fragments. */
        {ETHERNET + 18, 0x0201}, {0, 0x0200},      /* Wrong destination. */
    };
    for (size_t i = 0; i < sizeof(ipv4_cases) / sizeof(ipv4_cases[0]); ++i) {
        struct frame frame = echo(0, "");
        put_be16(frame.bytes + ipv4_cases[i].offset, ipv4_cases[i].value);
        update_ip_checksum(&frame, IPV4);
        receive_echo(&frame);
        assert(parser_tx_length == 0);
    }
    struct frame invalid = echo(0, "");
    invalid.bytes[ETHERNET + 10] ^= 0x80;
    receive_echo(&invalid);
    assert(parser_tx_length == 0);
    invalid = echo(0, "");
    invalid.bytes[invalid.length - 1] = 0x80;
    receive_echo(&invalid);
    assert(parser_tx_length == 0);

    const struct { unsigned offset; uint16_t value; } dhcp_cases[] = {
        {UDP_OFF + 4, 7}, {UDP_OFF + 4, 8}, {UDP_OFF + 4, 0xffff},
        {UDP_OFF + 6, 1}, {UDP_OFF, 68}, {BOOTP_OFF + 4, 0},
        {BOOTP_OFF + 28, 0x0200},
    };
    for (size_t i = 0; i < sizeof(dhcp_cases) / sizeof(dhcp_cases[0]); ++i) {
        struct frame frame = dhcp(offer, sizeof(offer));
        put_be16(frame.bytes + dhcp_cases[i].offset, dhcp_cases[i].value);
        assert(receive_dhcp(&frame, 0) == 0);
    }
    struct frame frame = dhcp(offer, sizeof(offer));
    memset(frame.bytes + BOOTP_OFF + 16, 0, 4);
    assert(receive_dhcp(&frame, 0) == 0);
}

static void test_dhcp_options(void)
{
    struct frame frame = dhcp(offer, sizeof(offer));
    assert(receive_dhcp(&frame, 0) == STATION_IP);
    uint8_t padded[sizeof(offer) + 1] = {0};
    memcpy(padded + 1, offer, sizeof(offer));
    frame = dhcp(padded, sizeof(padded));
    assert(receive_dhcp(&frame, 0) == STATION_IP);

    for (size_t length = 0; length < sizeof(offer); ++length) {
        frame = dhcp(offer, length);
        assert(receive_dhcp(&frame, 0) == 0);
    }

    const uint8_t malformed[][5] = {
        {53, 0, 255},
        {54, 1, 10},
        {6, 3, 1, 2, 3},
        {3, 255},
    };
    const size_t lengths[] = {3, 3, 5, 2};
    for (size_t i = 0; i < sizeof(lengths) / sizeof(lengths[0]); ++i) {
        uint8_t options[sizeof(offer) + sizeof(malformed[0])];
        memcpy(options, malformed[i], lengths[i]);
        memcpy(options + lengths[i], offer, sizeof(offer));
        frame = dhcp(options, lengths[i] + sizeof(offer));
        assert(receive_dhcp(&frame, 0) == 0);
    }

    frame = dhcp(offer, sizeof(offer));
    uint8_t *options = frame.bytes + BOOTP_OFF + BOOTP;
    memset(options + 5, 0, 4);
    assert(receive_dhcp(&frame, 0) == 0);

    frame = dhcp(offer, sizeof(offer));
    options = frame.bytes + BOOTP_OFF + BOOTP;
    options[2] = 5;
    assert(receive_dhcp(&frame, PEER_IP) == STATION_IP);
    options[8] = 5;
    assert(receive_dhcp(&frame, PEER_IP) == 0);
}

int main(void)
{
    long size = sysconf(_SC_PAGESIZE);
    assert(size > 0);
    page_size = (size_t)size;
    void *mapping = mmap(NULL, 2 * page_size, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    assert(mapping != MAP_FAILED);
    guard_page = (uint8_t *)mapping + page_size;
    assert(mprotect(guard_page, page_size, PROT_NONE) == 0);

    test_echo();
    test_truncation();
    test_header_validation();
    test_dhcp_options();

    assert(munmap(mapping, 2 * page_size) == 0);
    puts("Guarded IPv4, ICMP, UDP and DHCP parser tests passed.");
    return 0;
}
