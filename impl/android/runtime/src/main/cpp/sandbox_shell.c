/*
 * dsh-sandbox-shell: 在 Linux 沙箱（PRoot + Debian rootfs）与系统 shell 之间
 * 选择的启动垫片。
 *
 * 它会被 symlink 成 `runtime/bin/bash`，终端与模型 bash 工具都从这里进：
 *
 *   * 沙箱**未就绪**（没有 DSH_SANDBOX_ROOT / 没有 `.dsh-ready` / proot 或 loader
 *     不在）→ 原样 exec `/system/bin/sh`，argv 一个字节不改。没装 Linux 沙箱的
 *     用户拿到的行为与以前 symlink 到 sh 完全一致。
 *   * 沙箱**就绪** → 拼 PRoot 参数并 exec `libdsh-proot.so`，把 guest 的
 *     `/bin/bash` 起在 Debian rootfs 里（工作区 / storage 绑进去）。
 *
 * 为什么是一个可执行文件而不是脚本：应用数据目录是 noexec，能 exec 的只有
 * nativeLibraryDir 下以 `lib*.so` 命名的 ELF（本文件用 -fPIE -pie 编成 PIE
 * 可执行文件，靠名字进 jniLibs）。
 *
 * 失败不静默回退到宿主 shell：`.dsh-ready` 在就表示用户期待命令跑在 Debian 里，
 * 这时悄悄落回 Android 的 mksh 会让人以为 apt 装了却没生效 —— 错误更好查。
 * 未就绪时的回退则不是失败，是「这个可选能力还没安装」的正常路径。
 *
 * SPDX-License-Identifier: AGPL-3.0-only
 * Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
 */

#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifdef __ANDROID__
#define HOST_FALLBACK_SH "/system/bin/sh"
#else
/* 仅本地 host 对照构建使用；Android 产物永远是 /system/bin/sh。 */
#define HOST_FALLBACK_SH "/bin/sh"
#endif

static void die(const char *fmt, ...) {
  va_list ap;
  fputs("dsh-sandbox-shell: ", stderr);
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
  fputc('\n', stderr);
  _exit(127);
}

static char *xstrdup(const char *s) {
  char *copy = strdup(s);
  if (copy == NULL) die("内存不足");
  return copy;
}

/** 拼两段并返回新分配的字符串。 */
static char *join2(const char *a, const char *b) {
  size_t la = strlen(a);
  size_t lb = strlen(b);
  char *out = malloc(la + lb + 1);
  if (out == NULL) die("内存不足");
  memcpy(out, a, la);
  memcpy(out + la, b, lb);
  out[la + lb] = '\0';
  return out;
}

/** 拼三段（workspace 绑定的 `path:path`）。 */
static char *join3(const char *a, const char *b, const char *c) {
  size_t la = strlen(a);
  size_t lb = strlen(b);
  size_t lc = strlen(c);
  char *out = malloc(la + lb + lc + 1);
  if (out == NULL) die("内存不足");
  memcpy(out, a, la);
  memcpy(out + la, b, lb);
  memcpy(out + la + lb, c, lc);
  out[la + lb + lc] = '\0';
  return out;
}

static int is_dir_readable(const char *path) {
  struct stat st;
  if (path == NULL || *path == '\0') return 0;
  if (stat(path, &st) != 0) return 0;
  if (!S_ISDIR(st.st_mode)) return 0;
  return access(path, R_OK | X_OK) == 0;
}

static int is_exec_file(const char *path) {
  struct stat st;
  if (path == NULL || *path == '\0') return 0;
  if (stat(path, &st) != 0) return 0;
  if (!S_ISREG(st.st_mode)) return 0;
  return access(path, X_OK) == 0;
}

static int file_exists(const char *path) {
  struct stat st;
  if (path == NULL || *path == '\0') return 0;
  return stat(path, &st) == 0;
}

/**
 * 是否是安全的绝对路径：必须以 `/` 开头，且不含任何 `..` 段。
 *
 * rootfs 内的目标目录由 `root + 绝对路径` 拼出来，允许 `..` 等于允许把
 * mkdir 写到 rootfs 外。这里在拼之前就拒绝，而不是靠事后 canonicalize。
 */
static int path_is_safe_abs(const char *path) {
  if (path == NULL || path[0] != '/') return 0;
  const char *p = path;
  while (*p != '\0') {
    if (*p == '/') {
      p++;
      continue;
    }
    const char *start = p;
    while (*p != '\0' && *p != '/') p++;
    size_t len = (size_t)(p - start);
    if (len == 2 && start[0] == '.' && start[1] == '.') return 0;
  }
  return 1;
}

/** `path` 是否等于 `dir` 或位于其下（按路径段，不是字符串前缀）。 */
static int path_in_dir(const char *path, const char *dir) {
  if (path == NULL || dir == NULL || dir[0] != '/') return 0;
  size_t dl = strlen(dir);
  while (dl > 1 && dir[dl - 1] == '/') dl--;
  if (strncmp(path, dir, dl) != 0) return 0;
  return path[dl] == '\0' || path[dl] == '/';
}

/** `mkdir -p`：逐段创建，已存在的目录（EEXIST 且确实是目录）视为成功。 */
static int mkdir_p(const char *path) {
  char *copy = xstrdup(path);
  size_t len = strlen(copy);
  if (len == 0) {
    free(copy);
    return -1;
  }
  for (char *p = copy + 1; *p != '\0'; p++) {
    if (*p != '/') continue;
    *p = '\0';
    if (mkdir(copy, 0755) != 0) {
      struct stat st;
      if (stat(copy, &st) != 0 || !S_ISDIR(st.st_mode)) {
        free(copy);
        return -1;
      }
    }
    *p = '/';
  }
  if (mkdir(copy, 0755) != 0) {
    struct stat st;
    if (stat(copy, &st) != 0 || !S_ISDIR(st.st_mode)) {
      free(copy);
      return -1;
    }
  }
  free(copy);
  return 0;
}

/**
 * 在 rootfs 下保证一个绝对路径目录存在。
 * 调用方保证 `root` 与 `abs` 都是安全绝对路径。
 */
static void ensure_rootfs_dir(const char *root, const char *abs) {
  char *full = join2(root, abs);
  if (mkdir_p(full) != 0) {
    int saved = errno;
    die("无法创建沙箱目录 %s：%s", full, strerror(saved));
  }
  free(full);
}

/**
 * 读 `sandbox_config.env`（`KEY=VALUE` 每行一条，无引号无空格）。
 *
 * 只认两个键：`ENABLED=0|1`、`DEFAULT_CWD=root|workspace`。文件不存在、
 * 路径不合法、读失败或行无法识别，都保持默认值（启用、root）。
 * 绝不因为配置读取失败而拒绝启动沙箱。
 */
static void read_sandbox_config(const char *path, int *enabled, int *cwd_workspace) {
  if (path == NULL || path[0] != '/') return;
  FILE *file = fopen(path, "r");
  if (file == NULL) return;
  char line[256];
  while (fgets(line, sizeof line, file) != NULL) {
    size_t len = strlen(line);
    while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r' ||
                       line[len - 1] == ' ' || line[len - 1] == '\t')) {
      line[--len] = '\0';
    }
    if (strcmp(line, "ENABLED=0") == 0) {
      *enabled = 0;
    } else if (strcmp(line, "ENABLED=1") == 0) {
      *enabled = 1;
    } else if (strcmp(line, "DEFAULT_CWD=workspace") == 0) {
      *cwd_workspace = 1;
    } else if (strcmp(line, "DEFAULT_CWD=root") == 0) {
      *cwd_workspace = 0;
    }
  }
  fclose(file);
}

#define MAX_ARGS 64

int main(int argc, char **argv) {
  const char *root = getenv("DSH_SANDBOX_ROOT");
  const char *proot = getenv("DSH_SANDBOX_PROOT");
  const char *loader = getenv("DSH_SANDBOX_LOADER");
  const char *libdir = getenv("DSH_SANDBOX_LIBDIR");
  const char *workspace = getenv("DSH_WORKSPACE_ROOT");

  /* ── 未就绪：原样回退系统 sh ──────────────────────────────────────── */
  int ready = is_dir_readable(root) && path_is_safe_abs(root);
  if (ready) {
    char *marker = join2(root, "/.dsh-ready");
    ready = file_exists(marker);
    free(marker);
  }
  if (ready) {
    ready = is_exec_file(proot) && is_exec_file(loader);
  }
  if (!ready) {
    execv(HOST_FALLBACK_SH, argv);
    die("无法执行回退 shell %s：%s", HOST_FALLBACK_SH, strerror(errno));
  }

  /* ── 沙箱配置（filesDir/sandbox_config.env，极简 KEY=VALUE）──────────
   * 文件不存在/读不到一律按默认：ENABLED=1、DEFAULT_CWD=root。
   * ENABLED=0 与「未就绪」走同一条 /system/bin/sh 回退，argv 原样。 */
  int sandbox_enabled = 1;
  int default_cwd_workspace = 0;
  read_sandbox_config(getenv("DSH_SANDBOX_CONFIG"), &sandbox_enabled, &default_cwd_workspace);
  if (!sandbox_enabled) {
    execv(HOST_FALLBACK_SH, argv);
    die("无法执行回退 shell %s：%s", HOST_FALLBACK_SH, strerror(errno));
  }

  if (libdir == NULL || *libdir == '\0' || !is_dir_readable(libdir)) {
    die("DSH_SANDBOX_LIBDIR 不可读（sandbox 已就绪但缺少 PRoot 依赖目录）");
  }

  /* ── 工作区：合法才绑定，不存在则跳过 ─────────────────────────────── */
  int has_workspace = 0;
  if (workspace != NULL && *workspace != '\0') {
    if (!path_is_safe_abs(workspace)) {
      die("DSH_WORKSPACE_ROOT 不是安全的绝对路径：%s", workspace);
    }
    struct stat st;
    if (stat(workspace, &st) == 0) {
      if (!S_ISDIR(st.st_mode)) {
        die("DSH_WORKSPACE_ROOT 不是目录：%s", workspace);
      }
      has_workspace = 1;
    }
  }

  /* 绑定目标与 guest cwd 依赖的目录必须在 rootfs 里真实存在。 */
  ensure_rootfs_dir(root, "/dev");
  ensure_rootfs_dir(root, "/proc");
  ensure_rootfs_dir(root, "/sys");
  ensure_rootfs_dir(root, "/storage");
  ensure_rootfs_dir(root, "/root");
  if (has_workspace) ensure_rootfs_dir(root, workspace);

  /* ── guest cwd：workspace / storage / sdcard 之下沿用它，否则默认目录 ── */
  const char *work = "/root";
  int cwd_chosen = 0;
  char cwd[PATH_MAX];
  if (getcwd(cwd, sizeof cwd) != NULL && path_is_safe_abs(cwd)) {
    if (has_workspace && path_in_dir(cwd, workspace)) {
      work = cwd;
      cwd_chosen = 1;
    } else if (path_in_dir(cwd, "/storage") || path_in_dir(cwd, "/sdcard")) {
      work = cwd;
      cwd_chosen = 1;
    }
  }
  if (!cwd_chosen && default_cwd_workspace && has_workspace && is_dir_readable(workspace)) {
    work = workspace;
  }

  /* ── 宿主侧 PRoot 需要的环境 ──────────────────────────────────────── */
  const char *old_tmp = getenv("TMPDIR");
  char *proot_tmp = xstrdup((old_tmp != NULL && *old_tmp != '\0') ? old_tmp
                                                                : "/data/local/tmp");
  if (mkdir_p(proot_tmp) != 0) {
    int saved = errno;
    die("PROOT_TMP_DIR 不可用（%s）：%s", proot_tmp, strerror(saved));
  }
  char *l2s_dir = join2(proot_tmp, "/proot-l2s");
  if (mkdir_p(l2s_dir) != 0) {
    int saved = errno;
    die("PROOT_L2S_DIR 不可用（%s）：%s", l2s_dir, strerror(saved));
  }

  if (setenv("HOME", "/root", 1) != 0 ||
      setenv("USER", "root", 1) != 0 ||
      setenv("LOGNAME", "root", 1) != 0 ||
      setenv("SHELL", "/bin/bash", 1) != 0 ||
      setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1) != 0 ||
      setenv("LANG", "C.UTF-8", 1) != 0 ||
      setenv("TMPDIR", "/tmp", 1) != 0) {
    die("设置 guest 环境失败：%s", strerror(errno));
  }
  if (setenv("LD_LIBRARY_PATH", libdir, 1) != 0 ||
      setenv("PROOT_LOADER", loader, 1) != 0 ||
      setenv("PROOT_TMP_DIR", proot_tmp, 1) != 0 ||
      setenv("PROOT_L2S_DIR", l2s_dir, 1) != 0) {
    die("设置 PRoot 环境失败：%s", strerror(errno));
  }
  /* TERM 等其余环境原样保留（终端设置由 pty 层注入）。 */

  /* ── 参数表 ───────────────────────────────────────────────────────── */
  char *args[MAX_ARGS];
  int n = 0;
#define ADD_ARG(value)                                    \
  do {                                                    \
    if (n >= MAX_ARGS - 1) die("PRoot 参数过多");         \
    args[n++] = (char *)(value);                          \
  } while (0)

  ADD_ARG(proot);
  ADD_ARG("--kill-on-exit");
  ADD_ARG("--root-id");
  ADD_ARG(join2("--rootfs=", root));
  ADD_ARG("-b");
  ADD_ARG("/dev");
  ADD_ARG("-b");
  ADD_ARG("/proc");
  ADD_ARG("-b");
  ADD_ARG("/sys");
  ADD_ARG("-b");
  ADD_ARG("/storage");
  if (has_workspace) {
    ADD_ARG("-b");
    ADD_ARG(join3(workspace, ":", workspace));
  }
  ADD_ARG("-w");
  ADD_ARG(join2("", work));
  ADD_ARG("/bin/bash");
  if (argc <= 1) {
    /* 交互终端（无参数）：login shell，让 /etc/profile 与 PATH 生效。 */
    ADD_ARG("-l");
  } else {
    for (int i = 1; i < argc; i++) ADD_ARG(argv[i]);
  }
  args[n] = NULL;
#undef ADD_ARG

  execv(proot, args);
  die("无法启动 PRoot（%s）：%s", proot, strerror(errno));
}
