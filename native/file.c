#define _POSIX_C_SOURCE 200809L
#define _FILE_OFFSET_BITS 64
#define _CRT_SECURE_NO_WARNINGS

#include "moonbit.h"
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#else
#include <unistd.h>
#endif

enum file_kind {
  FILE_INPUT,
  FILE_NEW_OUTPUT,
  FILE_STDIN,
  FILE_STDOUT,
  FILE_STDERR
};

struct mooncdb_file {
  FILE *stream;
  enum file_kind kind;
  int open_error;
  uint64_t position;
  uint64_t length;
};

static int io_errno(void) {
  return errno == 0 ? EIO : errno;
}

static int close_stream(struct mooncdb_file *file) {
  FILE *stream = file->stream;
  file->stream = NULL;
  if (stream == NULL) {
    return 0;
  }
  if (file->kind == FILE_INPUT || file->kind == FILE_NEW_OUTPUT) {
    return fclose(stream) == 0 ? 0 : -io_errno();
  }
  if (file->kind != FILE_STDIN && fflush(stream) != 0) {
    return -io_errno();
  }
  return 0;
}

static void finalize_file(void *payload) {
  close_stream(payload);
}

static struct mooncdb_file *new_file(FILE *stream, enum file_kind kind, int failure) {
  struct mooncdb_file *file =
      moonbit_make_external_object(finalize_file, sizeof(struct mooncdb_file));
  *file = (struct mooncdb_file){stream, kind, failure, 0, 0};
  return file;
}

#ifdef _WIN32
typedef wchar_t path_char;

static path_char *make_path(moonbit_bytes_t bytes, int32_t length) {
  int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                  (const char *)bytes, length, NULL, 0);
  if (count == 0) {
    errno = EINVAL;
    return NULL;
  }
  path_char *path = malloc(((size_t)count + 1) * sizeof(*path));
  if (path == NULL) {
    return NULL;
  }
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                          (const char *)bytes, length, path, count) != count) {
    free(path);
    errno = EINVAL;
    return NULL;
  }
  path[count] = L'\0';
  return path;
}

static FILE *open_path(const path_char *path, int create) {
  return _wfopen(path, create ? L"wbx" : L"rb");
}

static int remove_path(const path_char *path) {
  return _wunlink(path);
}
#else
typedef char path_char;

static path_char *make_path(moonbit_bytes_t bytes, int32_t length) {
  path_char *path = malloc((size_t)length + 1);
  if (path != NULL) {
    memcpy(path, bytes, length);
    path[length] = '\0';
  }
  return path;
}

static FILE *open_path(const path_char *path, int create) {
  return fopen(path, create ? "wbx" : "rb");
}

static int remove_path(const path_char *path) {
  return unlink(path);
}
#endif

static path_char *checked_path(moonbit_bytes_t bytes) {
  int32_t length = Moonbit_array_length(bytes);
  if (length == 0 || memchr(bytes, '\0', length) != NULL) {
    errno = EINVAL;
    return NULL;
  }
  return make_path(bytes, length);
}

struct mooncdb_file *mooncdb_file_open(moonbit_bytes_t bytes, int32_t create) {
  enum file_kind kind = create ? FILE_NEW_OUTPUT : FILE_INPUT;
  path_char *path = checked_path(bytes);
  if (path == NULL) {
    return new_file(NULL, kind, -io_errno());
  }
  FILE *stream = open_path(path, create);
  int failure = stream == NULL ? -io_errno() : 0;
  free(path);
  return new_file(stream, kind, failure);
}

struct mooncdb_file *mooncdb_file_standard(int32_t number) {
  enum file_kind kind = number == 0 ? FILE_STDIN :
                        number == 1 ? FILE_STDOUT : FILE_STDERR;
  FILE *stream = number == 0 ? stdin : number == 1 ? stdout : stderr;
#ifdef _WIN32
  if (_setmode(_fileno(stream), _O_BINARY) < 0) {
    return new_file(NULL, kind, -io_errno());
  }
#endif
  return new_file(stream, kind, 0);
}

int32_t mooncdb_file_status(struct mooncdb_file *file) {
  return file->open_error;
}

int32_t mooncdb_file_close(struct mooncdb_file *file) {
  return close_stream(file);
}

int32_t mooncdb_file_remove(moonbit_bytes_t bytes) {
  path_char *path = checked_path(bytes);
  if (path == NULL) {
    return -io_errno();
  }
  int status = remove_path(path) == 0 ? 0 : -io_errno();
  free(path);
  return status;
}

int64_t mooncdb_file_size(struct mooncdb_file *file) {
  if (file->stream == NULL) {
    return -EBADF;
  }
  if (file->kind == FILE_NEW_OUTPUT) {
    return (int64_t)file->length;
  }
  if (file->kind != FILE_INPUT) {
    return -ESPIPE;
  }
#ifdef _WIN32
  struct _stat64 facts;
  int status = _fstat64(_fileno(file->stream), &facts);
#else
  struct stat facts;
  int status = fstat(fileno(file->stream), &facts);
#endif
  if (status != 0) {
    return -io_errno();
  }
  return facts.st_size;
}

int32_t mooncdb_file_seek(struct mooncdb_file *file, uint64_t offset) {
  if (file->stream == NULL) {
    return -EBADF;
  }
  if (file->kind != FILE_INPUT && file->kind != FILE_NEW_OUTPUT) {
    return -ESPIPE;
  }
  if (offset > INT64_MAX) {
    return -EINVAL;
  }
  if (offset == file->position) {
    return 0;
  }
#ifdef _WIN32
  int status = _fseeki64(file->stream, (int64_t)offset, SEEK_SET);
#else
  int status = fseeko(file->stream, (off_t)offset, SEEK_SET);
#endif
  if (status != 0) {
    return -io_errno();
  }
  file->position = offset;
  return 0;
}

int32_t mooncdb_file_read(struct mooncdb_file *file, uint8_t *data, int32_t count) {
  if (file->stream == NULL ||
      (file->kind != FILE_INPUT && file->kind != FILE_STDIN)) {
    return -EBADF;
  }
  size_t received = fread(data, 1, (size_t)count, file->stream);
  file->position += received;
  return ferror(file->stream) ? -io_errno() : (int32_t)received;
}

int32_t mooncdb_file_write(struct mooncdb_file *file, moonbit_bytes_t bytes) {
  if (file->stream == NULL || file->kind == FILE_INPUT || file->kind == FILE_STDIN) {
    return -EBADF;
  }
  size_t length = Moonbit_array_length(bytes);
  if (file->position > INT64_MAX - length) {
    return -EINVAL;
  }
  size_t written = fwrite(bytes, 1, length, file->stream);
  file->position += written;
  if (file->position > file->length) {
    file->length = file->position;
  }
  return written == length ? 0 : -io_errno();
}
