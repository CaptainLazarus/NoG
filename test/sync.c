// Linked only into the Linux test executable. Each forked child arms one fault.
#include <errno.h>
#include <unistd.h>

static int remaining, mode;

void arm_sync_fault(int call, int fault) {
    remaining = call;
    mode = fault;
}

int __real_fsync(int fd);

int __wrap_fsync(int fd) {
    if (remaining <= 0 || --remaining != 0)
        return __real_fsync(fd);
    if (mode == 0)
        _exit(80);
    if (mode == 1) {
        if (__real_fsync(fd) != 0)
            _exit(81);
        _exit(80);
    }
    errno = EIO;
    return -1;
}
