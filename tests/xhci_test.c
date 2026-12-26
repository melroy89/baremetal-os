#include <assert.h>
#include <stdio.h>
#include <string.h>

extern int fixture_scratchpads(unsigned count);
static _Alignas(4096) unsigned char pages[1023][4096];
static unsigned allocated, limit;

void *page_alloc(void)
{
    if (allocated == limit) return NULL;
    return memset(pages[allocated++], 0xff, 4096);
}

int page_free(void *page)
{
    static const unsigned char zero[4096];
    assert(allocated && page == pages[allocated - 1]);
    assert(!memcmp(page, zero, sizeof zero));
    --allocated;
    return 0;
}

static void test_scratchpads(void)
{
    assert(fixture_scratchpads(0) == 0);
    limit = 17;
    assert(fixture_scratchpads(18) == -1 && allocated == 0);
    limit = 1023;
    assert(fixture_scratchpads(1023) == 0 && allocated == 0);
}

extern void *fixture_device(void);
extern void fixture_control_event(unsigned code, unsigned event);
extern void fixture_command_event(unsigned code);
extern unsigned fixture_operation(void);
extern unsigned fixture_submissions(void);
extern unsigned fixture_hid_room(unsigned free_bytes);
extern void fixture_pending_event(void);
extern unsigned fixture_events_consumed(void);
extern void xhci_recover(void *device, unsigned endpoint, unsigned clear_halt);
extern void xhci_poll(void);

#define UNEXPECTED(name) void name(void) { __builtin_trap(); }
UNEXPECTED(pci_memory_bar)
UNEXPECTED(pci_config_read32)
UNEXPECTED(pci_config_write32)
UNEXPECTED(pci_config_write16)

enum {
    SUCCESS = 1, TRANSACTION_ERROR = 4, STALL = 6,
    STATUS_STAGE = 0, SETUP_STAGE = 1, UNRELATED = 2,
    IDLE = 0, RESET = 14, STOP = 15, DEQUEUE = 16, CLEAR_HALT = 255,
    EP0 = 256,
};

static void test_halt_recovery(void)
{
    void *device = fixture_device();
    xhci_recover(device, 0, 1);
    assert(fixture_operation() == CLEAR_HALT && fixture_submissions() == 0);
    fixture_control_event(STALL, UNRELATED);
    fixture_control_event(SUCCESS, SETUP_STAGE);
    assert(fixture_operation() == CLEAR_HALT && fixture_submissions() == 0);
    fixture_control_event(SUCCESS, STATUS_STAGE);
    assert(fixture_operation() == RESET);
    fixture_command_event(19);          /* Reset rejected for the current state. */
    assert(fixture_operation() == STOP && fixture_submissions() == 0);
    fixture_command_event(SUCCESS);
    assert(fixture_operation() == DEQUEUE && fixture_submissions() == 0);
    fixture_command_event(SUCCESS);
    assert(fixture_operation() == IDLE && fixture_submissions() == 1);
}

static void test_ep0_retries(void)
{
    void *device = fixture_device();
    xhci_recover(device, 0, 1);
    for (unsigned attempt = 0; attempt < 2; ++attempt) {
        fixture_control_event(TRANSACTION_ERROR, SETUP_STAGE);
        assert(fixture_operation() == (EP0 | RESET));
        fixture_command_event(SUCCESS);
        assert(fixture_operation() == (EP0 | DEQUEUE));
        fixture_command_event(SUCCESS);
        assert(fixture_operation() == CLEAR_HALT && fixture_submissions() == 0);
    }
    fixture_control_event(TRANSACTION_ERROR, STATUS_STAGE);
    assert(fixture_operation() == IDLE && fixture_submissions() == 0);
}

static void test_backpressure(void)
{
    fixture_device();
    fixture_pending_event();
    assert(fixture_hid_room(39) == 0);
    xhci_poll();
    assert(fixture_events_consumed() == 0);
    assert(fixture_hid_room(40) == 1);
    xhci_poll();
    assert(fixture_events_consumed() == 1);
}

int main(void)
{
    test_scratchpads();
    test_backpressure();
    test_halt_recovery();
    test_ep0_retries();
    puts("xHCI HID queue capacity and asynchronous recovery passed.");
}
