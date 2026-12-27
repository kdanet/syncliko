// What the XAML compiler needs of kernel32.dll and the metadata reader of .NET Framework, for Mono on Linux. See check.sh.
#include <dlfcn.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// Files are only read. The process is short: what it opens is closed with it.
static struct { void *p; size_t n; } maps[4096];
intptr_t CreateFile(const char *path, int access, int share, void *sec, int mode, int flags, void *t) { return open(path, O_RDONLY); }
int GetFileType(intptr_t h) { return 1; }
int GetFileSize(intptr_t h, int *high) { struct stat s; if (fstat((int)h, &s)) return -1; if (high) *high = (int)(s.st_size >> 32); return (int)s.st_size; }
int CloseHandle(intptr_t h) { return 1; }
intptr_t CreateFileMapping(intptr_t h, void *sec, int prot, uint32_t hi, uint32_t lo, const char *name) { return dup((int)h); }
void *MapViewOfFile(intptr_t h, uint32_t access, uint32_t hi, uint32_t lo, intptr_t n) {
    struct stat s; if (fstat((int)h, &s)) return 0;
    void *p = mmap(0, s.st_size, PROT_READ | PROT_WRITE, MAP_PRIVATE, (int)h, 0); close((int)h);
    if (p == MAP_FAILED) return 0;
    for (int i = 0; i < 4096; i++) if (!maps[i].p) { maps[i].p = p; maps[i].n = s.st_size; break; }
    return p;
}
int UnmapViewOfFile(void *p) { for (int i = 0; i < 4096; i++) if (maps[i].p == p) { munmap(p, maps[i].n); maps[i].p = 0; return 1; } return 0; }

// The metadata reader of .NET Framework, taken from CoreCLR, which has the same one and exports it.
typedef struct { uint32_t a; uint16_t b, c; uint8_t d[8]; } G;
void *Dispenser(void) {
    static void *d; if (d) return d;
    char lib[512], core[512]; const char *dir = getenv("CORECLR"); if (!dir) return 0;
    snprintf(lib, 512, "%s/libcoreclr.so", dir); snprintf(core, 512, "%s/System.Private.CoreLib.dll", dir);
    void *h = dlopen(lib, RTLD_NOW); if (!h) return 0;
    int (*init)(const char *, const char *, int, const char **, const char **, void **, unsigned *) = dlsym(h, "coreclr_initialize");
    int (*get)(G *, G *, void **) = dlsym(h, "MetaDataGetDispenser");
    void *host; unsigned dom; const char *k[] = {"TRUSTED_PLATFORM_ASSEMBLIES"}, *v[] = {core};
    if (init("/usr/local/lib/xamlc/host.exe", "xamlc", 1, k, v, &host, &dom)) return 0;
    G cls = {0xE5CB7A31,0x7512,0x11d2,{0x89,0xCE,0,0x80,0xC7,0x92,0xE5,0xD8}}, unk = {0,0,0,{0xC0,0,0,0,0,0,0,0x46}};
    return get(&cls, &unk, &d) ? 0 : d;
}

// Makes `from` jump to `to` (arm64 and x64).
int Detour(char *from, void *to) {
    char *page = (char *)((uintptr_t)from & ~(uintptr_t)4095);
    if (mprotect(page, 8192, PROT_READ | PROT_WRITE | PROT_EXEC)) return 0;
#if defined(__aarch64__)
    uint32_t code[] = {0x58000050, 0xd61f0200}; memcpy(from, code, 8); memcpy(from + 8, &to, 8);
#else
    memcpy(from, "\x49\xbb", 2); memcpy(from + 2, &to, 8); memcpy(from + 10, "\x41\xff\xe3", 3);
#endif
    __builtin___clear_cache(from, from + 16);
    return 1;
}
