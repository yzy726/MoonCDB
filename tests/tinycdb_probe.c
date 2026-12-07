/* Windows binary streams and a byte-key query for the upstream TinyCDB CLI. */
#include "cdb.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef _WIN32
#include <io.h>
#else
#define O_BINARY 0
#endif

int tinycdb_main(int argc, char **argv);

static int hex_digit(char ch) {
  if (ch >= '0' && ch <= '9') {
    return ch - '0';
  }
  if (ch >= 'a' && ch <= 'f') {
    return ch - 'a' + 10;
  }
  return -1;
}

static int binary_query(const char *file, const char *hex) {
  size_t digits = strlen(hex);
  if (digits % 2 || digits / 2 > 65536) {
    return 2;
  }
  size_t length = digits / 2;
  unsigned char *key = malloc(length + 1);
  if (key == NULL) {
    return 2;
  }
  for (size_t index = 0; index < length; ++index) {
    int high = hex_digit(hex[index * 2]);
    int low = hex_digit(hex[index * 2 + 1]);
    if (high < 0 || low < 0) {
      free(key);
      return 2;
    }
    key[index] = (unsigned char)((high << 4) | low);
  }
  int fd = open(file, O_RDONLY | O_BINARY);
  struct cdb db;
  if (fd < 0 || cdb_init(&db, fd) != 0) {
    if (fd >= 0) {
      close(fd);
    }
    free(key);
    return 2;
  }
  struct cdb_find find;
  int result = cdb_findinit(&find, &db, key, (unsigned)length);
  int found = 0;
  if (result > 0) {
    while ((result = cdb_findnext(&find)) > 0) {
      unsigned value_length = cdb_datalen(&db);
      const void *value = cdb_getdata(&db);
      if (value == NULL || printf("+%zu,%u:", length, value_length) < 0 ||
          fwrite(key, 1, length, stdout) != length || fputs("->", stdout) < 0 ||
          fwrite(value, 1, value_length, stdout) != value_length ||
          putchar('\n') == EOF) {
        result = -1;
        break;
      }
      found = 1;
    }
  }
  if (found && (putchar('\n') == EOF || fflush(stdout) != 0)) {
    result = -1;
  }
  cdb_free(&db);
  close(fd);
  free(key);
  return result < 0 ? 2 : found ? 0 : 100;
}

int main(int argc, char **argv) {
#ifdef _WIN32
  _set_fmode(_O_BINARY);
  _setmode(_fileno(stdin), _O_BINARY);
  _setmode(_fileno(stdout), _O_BINARY);
#endif
  if (argc == 4 && strcmp(argv[1], "--binary-get") == 0) {
    return binary_query(argv[2], argv[3]);
  }
  return tinycdb_main(argc, argv);
}
