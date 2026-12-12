// Convert ASCII letters from a pipe, preserving other bytes.
long read_stdin(char *buffer, unsigned long size);
long write_stdout(const char *buffer, unsigned long size);

int main(void)
{
    char buffer[512];
    for (;;) {
        long count = read_stdin(buffer, sizeof buffer);
        if (count < 0)
            return 1;
        if (count == 0)
            return 0;
        for (long i = 0; i < count; ++i) {
            if (buffer[i] >= 'a' && buffer[i] <= 'z')
                buffer[i] -= 'a' - 'A';
        }
        if (write_stdout(buffer, count) != count)
            return 1;
    }
}
