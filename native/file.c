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
#include <direct.h>
#include <fcntl.h>
#include <io.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif

enum file_kind {
  FILE_INPUT,
  FILE_NEW_OUTPUT,
  FILE_TEMP_RW,
  FILE_STDIN,
  FILE_STDOUT,
  FILE_STDERR
};

enum last_io_op {
  OP_NONE = 0,
  OP_READ = 1,
  OP_WRITE = 2
};

struct mooncdb_file {
  FILE *stream;
  enum file_kind kind;
  int open_error;
  uint64_t position;
  uint64_t length;
  enum last_io_op last_op;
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
  if (file->kind == FILE_INPUT || file->kind == FILE_NEW_OUTPUT ||
      file->kind == FILE_TEMP_RW) {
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

static struct mooncdb_file *new_file(FILE *stream, enum file_kind kind,
                                     int failure, uint64_t length) {
  struct mooncdb_file *file =
      moonbit_make_external_object(finalize_file, sizeof(struct mooncdb_file));
  *file = (struct mooncdb_file){stream, kind, failure, 0, length, OP_NONE};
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

static FILE *open_path(const path_char *path, int mode) {
  if (mode == 0) {
    return _wfopen(path, L"rb");
  } else if (mode == 1) {
    return _wfopen(path, L"wbx");
  } else if (mode == 2) {
    return _wfopen(path, L"w+bx");
  } else {
    return _wfopen(path, L"r+b");
  }
}

static int remove_path(const path_char *path) {
  return _wunlink(path);
}

static int mkdir_path(const path_char *path) {
  return _wmkdir(path);
}

static int rmdir_path(const path_char *path) {
  return _wrmdir(path);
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

static FILE *open_path(const path_char *path, int mode) {
  if (mode == 0) {
    return fopen(path, "rb");
  } else if (mode == 1) {
    return fopen(path, "wbx");
  } else if (mode == 2) {
    return fopen(path, "w+bx");
  } else {
    return fopen(path, "r+b");
  }
}

static int remove_path(const path_char *path) {
  return unlink(path);
}

static int mkdir_path(const path_char *path) {
  return mkdir(path, 0700);
}

static int rmdir_path(const path_char *path) {
  return rmdir(path);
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

static int64_t query_stream_size(FILE *stream) {
#ifdef _WIN32
  struct _stat64 facts;
  int status = _fstat64(_fileno(stream), &facts);
#else
  struct stat facts;
  int status = fstat(fileno(stream), &facts);
#endif
  if (status != 0) {
    return -io_errno();
  }
  return facts.st_size;
}

struct mooncdb_file *mooncdb_file_open(moonbit_bytes_t bytes, int32_t mode) {
  enum file_kind kind = mode == 0 ? FILE_INPUT :
                        mode == 1 ? FILE_NEW_OUTPUT : FILE_TEMP_RW;
  path_char *path = checked_path(bytes);
  if (path == NULL) {
    return new_file(NULL, kind, -io_errno(), 0);
  }
  FILE *stream = open_path(path, mode);
  int failure = stream == NULL ? -io_errno() : 0;
  uint64_t initial_len = 0;
  if (stream != NULL && mode == 3) {
    int64_t sz = query_stream_size(stream);
    if (sz < 0) {
      fclose(stream);
      stream = NULL;
      failure = (int)sz;
    } else {
      initial_len = (uint64_t)sz;
    }
  }
  free(path);
  return new_file(stream, kind, failure, initial_len);
}

struct mooncdb_file *mooncdb_file_standard(int32_t number) {
  enum file_kind kind = number == 0 ? FILE_STDIN :
                        number == 1 ? FILE_STDOUT : FILE_STDERR;
  FILE *stream = number == 0 ? stdin : number == 1 ? stdout : stderr;
#ifdef _WIN32
  if (_setmode(_fileno(stream), _O_BINARY) < 0) {
    return new_file(NULL, kind, -io_errno(), 0);
  }
#endif
  return new_file(stream, kind, 0, 0);
}

int32_t mooncdb_file_status(struct mooncdb_file *file) {
  return file->open_error;
}

int32_t mooncdb_file_close(struct mooncdb_file *file) {
  return close_stream(file);
}

int32_t mooncdb_file_sync(struct mooncdb_file *file) {
  if (file->stream == NULL) {
    return -EBADF;
  }
  if (file->kind == FILE_INPUT || file->kind == FILE_STDIN) {
    return 0;
  }
  if (fflush(file->stream) != 0) {
    return -io_errno();
  }
#ifdef _WIN32
  int fd = _fileno(file->stream);
  if (_commit(fd) != 0) {
    return -io_errno();
  }
#else
  int fd = fileno(file->stream);
  if (fsync(fd) != 0) {
    return -io_errno();
  }
#endif
  return 0;
}

int32_t mooncdb_dir_sync(moonbit_bytes_t bytes) {
  path_char *path = checked_path(bytes);
  if (path == NULL) {
    return -io_errno();
  }
#ifdef _WIN32
  free(path);
  // Windows does not provide unprivileged directory fsync.
  return 1;
#else
  int fd = open(path, O_RDONLY | O_DIRECTORY);
  free(path);
  if (fd < 0) {
    return -io_errno();
  }
  int status = fsync(fd) == 0 ? 0 : -io_errno();
  close(fd);
  return status;
#endif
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

int32_t mooncdb_dir_create(moonbit_bytes_t bytes) {
  path_char *path = checked_path(bytes);
  if (path == NULL) {
    return -io_errno();
  }
  int status = mkdir_path(path) == 0 ? 0 : -io_errno();
  free(path);
  return status;
}

int32_t mooncdb_dir_remove(moonbit_bytes_t bytes) {
  path_char *path = checked_path(bytes);
  if (path == NULL) {
    return -io_errno();
  }
  int status = rmdir_path(path) == 0 ? 0 : -io_errno();
  free(path);
  return status;
}

int32_t mooncdb_replace_file(moonbit_bytes_t src_bytes,
                             moonbit_bytes_t dst_bytes) {
  path_char *src = checked_path(src_bytes);
  if (src == NULL) {
    return -io_errno();
  }
  path_char *dst = checked_path(dst_bytes);
  if (dst == NULL) {
    int err = -io_errno();
    free(src);
    return err;
  }
  int status = 0;
#ifdef _WIN32
  if (!MoveFileExW(src, dst, MOVEFILE_REPLACE_EXISTING)) {
    DWORD win_err = GetLastError();
    status = win_err == 0 ? -EIO : -(int32_t)win_err;
  }
#else
  if (rename(src, dst) != 0) {
    status = -io_errno();
  }
#endif
  free(src);
  free(dst);
  return status;
}

int32_t mooncdb_same_file(moonbit_bytes_t a_bytes, moonbit_bytes_t b_bytes) {
  path_char *a = checked_path(a_bytes);
  if (a == NULL) {
    return -io_errno();
  }
  path_char *b = checked_path(b_bytes);
  if (b == NULL) {
    int err = -io_errno();
    free(a);
    return err;
  }
  int result = 0;
#ifdef _WIN32
  HANDLE ha = CreateFileW(a, 0,
                          FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                          NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
  if (ha != INVALID_HANDLE_VALUE) {
    HANDLE hb = CreateFileW(b, 0,
                            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                            NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (hb != INVALID_HANDLE_VALUE) {
      BY_HANDLE_FILE_INFORMATION ia, ib;
      if (GetFileInformationByHandle(ha, &ia) &&
          GetFileInformationByHandle(hb, &ib)) {
        if (ia.dwVolumeSerialNumber == ib.dwVolumeSerialNumber &&
            ia.nFileIndexHigh == ib.nFileIndexHigh &&
            ia.nFileIndexLow == ib.nFileIndexLow) {
          result = 1;
        }
      }
      CloseHandle(hb);
    }
    CloseHandle(ha);
  }
#else
  struct stat sa, sb;
  if (stat(a, &sa) == 0 && stat(b, &sb) == 0) {
    if (sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino) {
      result = 1;
    }
  }
#endif
  free(a);
  free(b);
  return result;
}

int64_t mooncdb_pid(void) {
#ifdef _WIN32
  return (int64_t)GetCurrentProcessId();
#else
  return (int64_t)getpid();
#endif
}

int32_t mooncdb_is_windows(void) {
#ifdef _WIN32
  return 1;
#else
  return 0;
#endif
}

int64_t mooncdb_file_size(struct mooncdb_file *file) {
  if (file->stream == NULL) {
    return -EBADF;
  }
  if (file->kind == FILE_NEW_OUTPUT || file->kind == FILE_TEMP_RW) {
    return (int64_t)file->length;
  }
  if (file->kind != FILE_INPUT) {
    return -ESPIPE;
  }
  return query_stream_size(file->stream);
}

int32_t mooncdb_file_seek(struct mooncdb_file *file, uint64_t offset) {
  if (file->stream == NULL) {
    return -EBADF;
  }
  if (file->kind != FILE_INPUT && file->kind != FILE_NEW_OUTPUT &&
      file->kind != FILE_TEMP_RW) {
    return -ESPIPE;
  }
  if (offset > INT64_MAX) {
    return -EINVAL;
  }
  if (offset == file->position && file->kind != FILE_TEMP_RW) {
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
  file->last_op = OP_NONE;
  return 0;
}

int32_t mooncdb_file_read(struct mooncdb_file *file, uint8_t *data,
                          int32_t count) {
  if (file->stream == NULL ||
      (file->kind != FILE_INPUT && file->kind != FILE_STDIN &&
       file->kind != FILE_TEMP_RW)) {
    return -EBADF;
  }
  if (file->kind == FILE_TEMP_RW && file->last_op == OP_WRITE) {
    if (fflush(file->stream) != 0) {
      return -io_errno();
    }
  }
  size_t received = fread(data, 1, (size_t)count, file->stream);
  file->position += received;
  file->last_op = OP_READ;
  return ferror(file->stream) ? -io_errno() : (int32_t)received;
}

int32_t mooncdb_file_write(struct mooncdb_file *file, moonbit_bytes_t bytes) {
  if (file->stream == NULL || file->kind == FILE_INPUT ||
      file->kind == FILE_STDIN) {
    return -EBADF;
  }
  if (file->kind == FILE_TEMP_RW && file->last_op == OP_READ) {
#ifdef _WIN32
    if (_fseeki64(file->stream, (int64_t)file->position, SEEK_SET) != 0) {
      return -io_errno();
    }
#else
    if (fseeko(file->stream, (off_t)file->position, SEEK_SET) != 0) {
      return -io_errno();
    }
#endif
  }
  size_t length = Moonbit_array_length(bytes);
  if (file->position > INT64_MAX - length) {
    return -EINVAL;
  }
  size_t written = fwrite(bytes, 1, length, file->stream);
  file->position += written;
  file->last_op = OP_WRITE;
  if (file->position > file->length) {
    file->length = file->position;
  }
  return written == length ? 0 : -io_errno();
}
