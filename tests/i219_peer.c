#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum {
    BDF = 0x28,
    PCI_COMMAND = 4,
    PCI_RING_STATUS = 0xe4,
    PCI_DECODE = 2,
    PCI_DMA = 4,
    PCI_INTX_MASK = 1 << 10,
    CTRL = 0,
    STATUS = 8,
    EERD = 0x14,
    CTRL_EXT = 0x18,
    MDIC = 0x20,
    RCTL = 0x100,
    TCTL = 0x400,
    RDBAL = 0x2800,
    RDLEN = 0x2808,
    RDT = 0x2818,
    TDBAL = 0x3800,
    TDLEN = 0x3808,
    TDT = 0x3818,
    RAL = 0x5400,
    RAH = 0x5404,
    CTRL_RESET = 1 << 26,
    DRV_LOAD = 1 << 28,
    MDIC_READY = 1 << 28,
};

struct mmio_bar {
    volatile uint32_t *regs;
    size_t length;
};

struct descriptor {
    uint64_t address;
    uint16_t length;
    uint8_t checksum, command, status, errors;
    uint16_t special;
};

struct transfer {
    const char *error;
    size_t length;
};

extern const char *net_init(void);
extern void net_shutdown(void);
extern void net_irq_enable(void);
extern struct transfer net_tx_submit(const void *, size_t);
extern const char *net_tx_complete(void);
extern struct transfer net_rx_poll(void *, size_t);
extern unsigned net_rx_boundary(void);

const char ip_usage[] = "";
const char ramfs_not_found[] = "";
unsigned char ip_mode;

static volatile uint32_t regs[0x20000 / 4];
static _Alignas(4096) unsigned char dma_pages[6][4096];
static uint32_t device = 0x15bb8086;
static uint32_t command = PCI_DECODE | PCI_DMA;
static uint32_t power_state = 3;
static uint32_t flush_required = 1 << 8;
static unsigned dma_enables;
static unsigned pages_in_use;
static unsigned page_limit = 6;
static int reset_stuck;
static int eeprom_timeout, eeprom_invalid;
static unsigned eeprom_reads;

static int is_e1000e(void)
{
    return device == 0x10d38086;
}

int pci_driver_walk(int (*visit)(unsigned, uint32_t, void *), void *context,
                    unsigned exhaustive)
{
    (void)exhaustive;
    return visit(BDF, device, context);
}

uint32_t pci_config_read32(unsigned bdf, unsigned offset)
{
    assert(bdf == BDF);
    switch (offset) {
    case 0:
        return device;
    case PCI_COMMAND:
        return command | (1 << 20);
    case 0x34:
        return 0x40;
    case 0x40:
        return 1;
    case 0x44:
        return power_state;
    case PCI_RING_STATUS:
        return flush_required;
    default:
        __builtin_trap();
    }
}

void pci_config_write16(unsigned bdf, unsigned offset, unsigned value)
{
    assert(bdf == BDF);
    if (offset == 0x44) {
        power_state = value;
        return;
    }
    assert(offset == PCI_COMMAND);
    if (value & PCI_DMA) {
        assert(value & PCI_DECODE);
        assert(is_e1000e() || (value & PCI_INTX_MASK));
        assert((regs[RCTL / 4] & 2) == 0 && (regs[TCTL / 4] & 2) == 0);
        assert(regs[RDLEN / 4] == 128 && regs[TDLEN / 4] == 128);
        assert(regs[RDBAL / 4] != 0 && regs[TDBAL / 4] != 0);
        if (!dma_enables++ && !is_e1000e()) {
            const struct descriptor *dummy = (void *)(uintptr_t)regs[TDBAL / 4];
            assert(dummy->length == 512 && dummy->address != 0);
            assert(regs[RDT / 4] == 0);
        } else {
            assert(regs[RDBAL / 4] == (uintptr_t)dma_pages[0]);
            assert(regs[RDT / 4] == 7);
        }
    }
    command = value;
}

struct mmio_bar pci_memory_bar(unsigned bdf, unsigned index)
{
    assert(bdf == BDF && index == 0 && power_state == 0);
    assert((command & (PCI_DECODE | PCI_DMA)) == 0);
    return (struct mmio_bar){regs, sizeof(regs)};
}

uint64_t timer_ns(void)
{
    static uint64_t ns;
    if (regs[MDIC / 4] && !(regs[MDIC / 4] & MDIC_READY))
        regs[MDIC / 4] = MDIC_READY | 0x1234;
    if (regs[CTRL / 4] & CTRL_RESET) {
        assert(!(command & PCI_DMA));
        if (!reset_stuck)
            regs[CTRL / 4] &= ~CTRL_RESET;
    }
    if (is_e1000e() && regs[EERD / 4] && !(regs[EERD / 4] & 2) && !eeprom_timeout) {
        static const uint16_t mac_words[] = {0x5452, 0x1200, 0x5634};
        unsigned word = (regs[EERD / 4] >> 2) & 0x3fff;
        assert(word == eeprom_reads++ && word < 3);
        regs[EERD / 4] |= 2 | ((uint32_t)(eeprom_invalid ? 0 : mac_words[word]) << 16);
    }
    if (flush_required && (command & PCI_DMA) && regs[TDT / 4] == 1)
        flush_required = 0;
    return ns += 1000000;
}

void *page_alloc(void)
{
    if (pages_in_use == page_limit)
        return NULL;
    return dma_pages[pages_in_use++];
}

void page_free(const void *page)
{
    assert(pages_in_use && page == dma_pages[--pages_in_use]);
}

#define UNEXPECTED(name) void name(void) { __builtin_trap(); }
UNEXPECTED(console_write)
UNEXPECTED(console_write_cstr)
UNEXPECTED(copy_operand)
UNEXPECTED(format_hex_raw)
UNEXPECTED(ip_command)
UNEXPECTED(ip_info)
UNEXPECTED(jobs_network_checkpoint)
UNEXPECTED(pci_irq_return)
UNEXPECTED(str_eq)
UNEXPECTED(user_file_close)
UNEXPECTED(user_file_open_at)
UNEXPECTED(user_file_read)
UNEXPECTED(write_u64)

static void check_frames(void)
{
    static const unsigned char frame[14] = {0, 1, 2, 3, 4};
    unsigned char received[60];
    struct descriptor *rx = (void *)(uintptr_t)regs[RDBAL / 4];
    struct descriptor *tx = (void *)(uintptr_t)regs[TDBAL / 4];

    struct transfer result = net_tx_submit(frame, sizeof(frame));
    assert(result.error == NULL && result.length == 60);
    assert(tx[0].length == 60 && tx[0].command == 0x0b && regs[TDT / 4] == 1);
    assert(!memcmp((const void *)(uintptr_t)tx[0].address, frame, sizeof(frame)));
    tx[0].status = 1;
    assert(net_tx_complete() == NULL);

    memcpy((void *)(uintptr_t)rx[0].address, frame, sizeof(frame));
    rx[0].length = sizeof(frame);
    rx[0].status = 3;
    assert(net_rx_boundary() == 1);
    result = net_rx_poll(received, sizeof(received));
    assert(result.error == NULL && result.length == sizeof(frame));
    assert(!memcmp(received, frame, sizeof(frame)));
    assert(rx[0].status == 0 && regs[RDT / 4] == 0);
}

static void check_e1000e(const char *scenario)
{
    device = 0x10d38086;
    power_state = 0;
    regs[RAL / 4] = 0;
    regs[RAH / 4] = 0;
    eeprom_timeout = !strcmp(scenario, "e1000e-eeprom-timeout");
    eeprom_invalid = !strcmp(scenario, "e1000e-invalid-mac");
    const char *error = net_init();
    if (eeprom_timeout || eeprom_invalid) {
        assert(error && strstr(error, "no valid station address"));
        assert(!(command & PCI_DMA) && pages_in_use == 0 && dma_enables == 0);
        assert(eeprom_reads == (eeprom_timeout ? 0 : 3));
        return;
    }
    assert(!strcmp(scenario, "e1000e-eeprom"));
    assert(!error && eeprom_reads == 3 && dma_enables == 1);
    assert(regs[RAL / 4] == 0x12005452 && regs[RAH / 4] == 0x80005634);
    check_frames();
    net_shutdown();
    assert(!(command & PCI_DMA) && regs[RCTL / 4] == 0 && regs[TCTL / 4] == 0);
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    regs[STATUS / 4] = 2;
    regs[TDLEN / 4] = 128;              /* Rings previously supplied by firmware. */
    regs[RAL / 4] = 0x12005452;
    regs[RAH / 4] = 0x80005634;
    if (!strncmp(argv[1], "e1000e-", 7)) {
        check_e1000e(argv[1]);
    } else if (!strcmp(argv[1], "unmatched")) {
        device = 0x125b8086;            /* I226 is a different controller. */
        assert(net_init() != NULL && dma_enables == 0 && power_state == 3);
    } else if (!strcmp(argv[1], "reset-timeout")) {
        reset_stuck = 1;
        assert(strstr(net_init(), "reset timed out"));
        assert(!(command & PCI_DMA) && pages_in_use == 0 && dma_enables == 1);
    } else if (!strcmp(argv[1], "allocation-failure")) {
        page_limit = 2;
        assert(strstr(net_init(), "No free DMA pages"));
        assert(!(command & PCI_DMA) && pages_in_use == 0 && dma_enables == 1);
    } else {
        assert(!strcmp(argv[1], "frames"));
        assert(net_init() == NULL);
        assert(dma_enables == 2 && pages_in_use == 6);
        assert(regs[CTRL_EXT / 4] & DRV_LOAD);
        net_irq_enable();              /* The polling backend never uses port I/O. */
        check_frames();
        net_shutdown();
        assert(!(command & PCI_DMA) && !(regs[CTRL_EXT / 4] & DRV_LOAD));
        assert(regs[RCTL / 4] == 0 && regs[TCTL / 4] == 0);
    }
    printf("Intel Ethernet fixture passed: %s\n", argv[1]);
}
