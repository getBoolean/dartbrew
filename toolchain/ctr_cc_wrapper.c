/*
 * Host C compiler/linker/archiver wrapper for CTR package:hooks builds.
 *
 * Avoids shell/.cmd argument splitting and injection on Windows and POSIX.
 * Copy or hardlink this binary as ctr-gcc, ctr-ld, and ctr-gcc-ar beside a
 * sibling toolchain.cfg file containing one key=value line per entry:
 *   gcc=/abs/path/to/arm-none-eabi-gcc
 *   ld=/abs/path/to/arm-none-eabi-ld
 *   ar=/abs/path/to/arm-none-eabi-ar
 *   flag=-marm
 *   flag=-march=armv6k
 *   ...
 */
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <unistd.h>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#endif
#endif

typedef struct {
  char** items;
  size_t count;
  size_t capacity;
} StrList;

static void ListPush(StrList* list, const char* value) {
  if (list->count == list->capacity) {
    size_t next = list->capacity == 0 ? 16 : list->capacity * 2;
    char** grown = (char**)realloc(list->items, next * sizeof(char*));
    if (!grown) {
      fprintf(stderr, "ctr-cc-wrapper: out of memory\n");
      exit(1);
    }
    list->items = grown;
    list->capacity = next;
  }
  size_t len = strlen(value);
  char* copy = (char*)malloc(len + 1);
  if (!copy) {
    fprintf(stderr, "ctr-cc-wrapper: out of memory\n");
    exit(1);
  }
  memcpy(copy, value, len + 1);
  list->items[list->count++] = copy;
}

static int HasSuffixInsensitive(const char* str, const char* suffix) {
  size_t slen = strlen(str);
  size_t suflen = strlen(suffix);
  if (slen < suflen) return 0;
  for (size_t i = 0; i < suflen; ++i) {
    if (tolower((unsigned char)str[slen - suflen + i]) !=
        tolower((unsigned char)suffix[i])) {
      return 0;
    }
  }
  return 1;
}

static const char* BaseName(const char* path) {
  const char* slash = strrchr(path, '/');
  const char* bslash = strrchr(path, '\\');
  const char* sep = NULL;
  if (slash && bslash) {
    sep = slash > bslash ? slash : bslash;
  } else {
    sep = slash ? slash : bslash;
  }
  return sep ? sep + 1 : path;
}

static int GetExecutablePath(char* out, size_t cap, const char* argv0) {
#if defined(_WIN32)
  (void)argv0;
  DWORD n = GetModuleFileNameA(NULL, out, (DWORD)cap);
  return n > 0 && n < cap;
#elif defined(__APPLE__)
  (void)argv0;
  uint32_t size = (uint32_t)cap;
  return _NSGetExecutablePath(out, &size) == 0;
#else
  ssize_t n = readlink("/proc/self/exe", out, cap - 1);
  if (n > 0 && (size_t)n < cap - 1) {
    out[n] = '\0';
    return 1;
  }
  if (n >= (ssize_t)(cap - 1)) {
    return 0;
  }
  if (strlen(argv0) < cap) {
    strcpy(out, argv0);
    return 1;
  }
  return 0;
#endif
}

static int ShouldDropFlag(const char* arg) {
  if (strncmp(arg, "-Wl,-rpath", 10) == 0) return 1;
  if (strncmp(arg, "--target=", 9) == 0) return 1;
  if (strncmp(arg, "-Wl,-z,max-page-size=", 21) == 0) return 1;
  return 0;
}

#if defined(_WIN32)
static void AppendQuotedWinArg(char** buf, size_t* len, size_t* cap,
                               const char* arg) {
  int need_quotes = (*arg == '\0');
  for (const char* p = arg; *p; ++p) {
    if (*p == ' ' || *p == '\t' || *p == '"') {
      need_quotes = 1;
      break;
    }
  }
  size_t extra = strlen(arg) * 2 + 4;
  if (*len + extra >= *cap) {
    size_t next = (*cap == 0 ? 256 : *cap * 2) + extra;
    char* grown = (char*)realloc(*buf, next);
    if (!grown) exit(1);
    *buf = grown;
    *cap = next;
  }
  if (*len > 0) (*buf)[(*len)++] = ' ';
  if (!need_quotes) {
    size_t n = strlen(arg);
    memcpy(*buf + *len, arg, n);
    *len += n;
    (*buf)[*len] = '\0';
    return;
  }
  (*buf)[(*len)++] = '"';
  size_t backslashes = 0;
  for (const char* p = arg; *p; ++p) {
    if (*p == '\\') {
      backslashes++;
    } else if (*p == '"') {
      for (size_t i = 0; i < backslashes * 2 + 1; ++i) (*buf)[(*len)++] = '\\';
      (*buf)[(*len)++] = '"';
      backslashes = 0;
    } else {
      for (size_t i = 0; i < backslashes; ++i) (*buf)[(*len)++] = '\\';
      backslashes = 0;
      (*buf)[(*len)++] = *p;
    }
  }
  for (size_t i = 0; i < backslashes * 2; ++i) (*buf)[(*len)++] = '\\';
  (*buf)[(*len)++] = '"';
  (*buf)[*len] = '\0';
}

static int ExecProcess(const char* exe, const StrList* args) {
  char* cmdline = NULL;
  size_t len = 0, cap = 0;
  for (size_t i = 0; i < args->count; ++i) {
    AppendQuotedWinArg(&cmdline, &len, &cap, args->items[i]);
  }
  STARTUPINFOA si;
  PROCESS_INFORMATION pi;
  ZeroMemory(&si, sizeof(si));
  si.cb = sizeof(si);
  ZeroMemory(&pi, sizeof(pi));
  if (!CreateProcessA(exe, cmdline, NULL, NULL, TRUE, 0, NULL, NULL, &si,
                      &pi)) {
    fprintf(stderr, "ctr-cc-wrapper: CreateProcessA(%s) failed (%lu)\n", exe,
            (unsigned long)GetLastError());
    free(cmdline);
    return 127;
  }
  WaitForSingleObject(pi.hProcess, INFINITE);
  DWORD code = 1;
  GetExitCodeProcess(pi.hProcess, &code);
  CloseHandle(pi.hProcess);
  CloseHandle(pi.hThread);
  free(cmdline);
  return (int)code;
}
#else
static int ExecProcess(const char* exe, const StrList* args) {
  char** argv = (char**)malloc((args->count + 1) * sizeof(char*));
  if (!argv) return 1;
  for (size_t i = 0; i < args->count; ++i) argv[i] = args->items[i];
  argv[args->count] = NULL;
  execv(exe, argv);
  perror("ctr-cc-wrapper: execv");
  free(argv);
  return 127;
}
#endif

int main(int argc, char** argv) {
  char exe_path[4096];
  if (!GetExecutablePath(exe_path, sizeof(exe_path), argv[0])) {
    fprintf(stderr, "ctr-cc-wrapper: cannot locate executable path\n");
    return 1;
  }
  const char* base = BaseName(exe_path);
  char cfg_path[4096];
  size_t dir_len = (size_t)(base - exe_path);
  if (dir_len + 16 >= sizeof(cfg_path)) {
    fprintf(stderr, "ctr-cc-wrapper: executable path too long\n");
    return 1;
  }
  memcpy(cfg_path, exe_path, dir_len);
  strcpy(cfg_path + dir_len, "toolchain.cfg");

  FILE* cfg = fopen(cfg_path, "r");
  if (!cfg) {
    fprintf(stderr, "ctr-cc-wrapper: cannot open %s\n", cfg_path);
    return 1;
  }
  char gcc_path[4096] = {0};
  char ld_path[4096] = {0};
  char ar_path[4096] = {0};
  StrList flags = {0, 0, 0};
  StrList shared_flags = {0, 0, 0};
  char line[4096];
  while (fgets(line, sizeof(line), cfg)) {
    size_t n = strlen(line);
    if (n == sizeof(line) - 1 && line[n - 1] != '\n') {
      int ch = fgetc(cfg);
      if (ch != EOF && ch != '\n') {
        fprintf(stderr, "ctr-cc-wrapper: line too long in %s\n", cfg_path);
        fclose(cfg);
        return 1;
      }
    }
    while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = '\0';
    if (strncmp(line, "gcc=", 4) == 0) {
      strncpy(gcc_path, line + 4, sizeof(gcc_path) - 1);
    } else if (strncmp(line, "ld=", 3) == 0) {
      strncpy(ld_path, line + 3, sizeof(ld_path) - 1);
    } else if (strncmp(line, "ar=", 3) == 0) {
      strncpy(ar_path, line + 3, sizeof(ar_path) - 1);
    } else if (strncmp(line, "flag=", 5) == 0) {
      ListPush(&flags, line + 5);
    } else if (strncmp(line, "shared_flag=", 12) == 0) {
      ListPush(&shared_flags, line + 12);
    }
  }
  if (ferror(cfg)) {
    fprintf(stderr, "ctr-cc-wrapper: failed reading %s\n", cfg_path);
    fclose(cfg);
    return 1;
  }
  fclose(cfg);

  int is_ar = strstr(base, "-gcc-ar") != NULL ||
              HasSuffixInsensitive(base, "ar") ||
              HasSuffixInsensitive(base, "ar.exe");
  int is_ld = !is_ar && (strstr(base, "-ld") != NULL);
  const char* target = is_ar ? ar_path : (is_ld ? ld_path : gcc_path);
  if (!target[0]) {
    fprintf(stderr, "ctr-cc-wrapper: missing tool path for %s in %s\n", base,
            cfg_path);
    return 1;
  }

  StrList out = {0, 0, 0};
  ListPush(&out, target);

  if (is_ar) {
    for (int i = 1; i < argc; ++i) ListPush(&out, argv[i]);
    return ExecProcess(target, &out);
  }

  int version_only = 0;
  int is_shared = 0;
  for (int i = 1; i < argc; ++i) {
    if (strcmp(argv[i], "--version") == 0 || strcmp(argv[i], "-dumpversion") == 0 ||
        strcmp(argv[i], "-dumpfullversion") == 0) {
      version_only = 1;
    }
    if (strcmp(argv[i], "-shared") == 0 || strcmp(argv[i], "--shared") == 0) {
      is_shared = 1;
    }
  }

  if (!version_only && !is_ld) {
    for (size_t i = 0; i < flags.count; ++i) ListPush(&out, flags.items[i]);
    if (is_shared) {
      if (shared_flags.count > 0) {
        for (size_t i = 0; i < shared_flags.count; ++i) {
          ListPush(&out, shared_flags.items[i]);
        }
      } else {
        ListPush(&out, "-nostdlib");
        ListPush(&out, "-Wl,-Bsymbolic");
        ListPush(&out, "-Wl,--hash-style=sysv");
        ListPush(&out, "-Wl,-z,max-page-size=0x1000");
      }
    }
  }

  for (int i = 1; i < argc; ++i) {
    if (!version_only && ShouldDropFlag(argv[i])) continue;
    ListPush(&out, argv[i]);
  }
  return ExecProcess(target, &out);
}
