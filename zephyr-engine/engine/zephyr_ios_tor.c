/* Built-in Tor for .onion nodes (the iOS counterpart of the Android app's TorService).
 *
 * tor runs inside the app on its own thread (tor_run_main), linked from the same static archive
 * as the wallet engine and against the same OpenSSL, so there is one OpenSSL in the app.
 * The app talks to it over an "owning controller" socket pair that tor creates
 * (tor_main_configuration_setup_control_socket): already authenticated, never a TCP port, and tor
 * exits if the app closes it. The SOCKS port is 127.0.0.1:auto; GETINFO net/listeners/socks
 * tells which port tor picked. */
#include "zephyr_ios.h"

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

/* tor's embedding API (src/feature/api/tor_api.h, stable since tor 0.3.5). On POSIX a
 * tor_control_socket_t is an int. */
typedef struct tor_main_configuration_t tor_main_configuration_t;
tor_main_configuration_t *tor_main_configuration_new(void);
int tor_main_configuration_set_command_line(tor_main_configuration_t *cfg, int argc, char *argv[]);
int tor_main_configuration_setup_control_socket(tor_main_configuration_t *cfg);
void tor_main_configuration_free(tor_main_configuration_t *cfg);
int tor_run_main(const tor_main_configuration_t *cfg);

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;   /* state + control socket I/O */
static int g_state = 0;          /* 0 never started, 1 running, 2 exited */
static int g_ctrl = -1;
static int g_socks = 0;          /* cached SOCKS port */
static int g_exit = 0;           /* tor_run_main's result once it has returned */
static tor_main_configuration_t *g_cfg = NULL;
static char *g_argv[32];
static int g_argc = 0;

static void set_err(char **err, const char *m) {
  if (err) *err = strdup(m);
}

static void *tor_thread(void *arg) {
  (void)arg;
  int rc = tor_run_main(g_cfg);
  pthread_mutex_lock(&g_lock);
  g_exit = rc;
  g_state = 2;
  if (g_ctrl >= 0) { close(g_ctrl); g_ctrl = -1; }
  g_socks = 0;
  pthread_mutex_unlock(&g_lock);
  return NULL;
}

static void add_arg(const char *a) {
  if (g_argc < (int)(sizeof g_argv / sizeof g_argv[0]) - 1) g_argv[g_argc++] = strdup(a);
}

int zios_tor_start(const char *data_dir, char **err) {
  if (err) *err = NULL;
  pthread_mutex_lock(&g_lock);
  if (g_state == 1) { pthread_mutex_unlock(&g_lock); return 0; }
  if (g_state == 2) {
    /* tor_run_main can run once per process; the app has to be restarted */
    pthread_mutex_unlock(&g_lock);
    set_err(err, "Tor stopped; restart Aeolus");
    return -1;
  }
  if (!data_dir || !*data_dir) { pthread_mutex_unlock(&g_lock); set_err(err, "no tor data dir"); return -1; }
  mkdir(data_dir, 0700);

  add_arg("tor");
  add_arg("--ignore-missing-torrc");
  add_arg("--DataDirectory"); add_arg(data_dir);
  add_arg("--SocksPort"); add_arg("127.0.0.1:auto");
  add_arg("--ClientOnly"); add_arg("1");
  add_arg("--AvoidDiskWrites"); add_arg("1");
  add_arg("--__DisableSignalHandlers"); add_arg("1");   /* the app owns the process's signals */
  /* notices go to <data_dir>/tor.log (new each launch): Email Debug Log shows its last lines */
  {
    char logf[1200];
    snprintf(logf, sizeof logf, "%s/tor.log", data_dir);
    unlink(logf);
    char spec[1300];
    snprintf(spec, sizeof spec, "notice file %s", logf);
    add_arg("--Log"); add_arg(spec);
  }
  add_arg("--ClientUseIPv6"); add_arg("1");
  g_argv[g_argc] = NULL;

  g_cfg = tor_main_configuration_new();
  if (!g_cfg) { pthread_mutex_unlock(&g_lock); set_err(err, "tor config failed"); return -1; }
  g_ctrl = tor_main_configuration_setup_control_socket(g_cfg);
  if (g_ctrl < 0) { pthread_mutex_unlock(&g_lock); set_err(err, "tor control socket failed"); return -1; }
  struct timeval tv = {5, 0};
  setsockopt(g_ctrl, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
  setsockopt(g_ctrl, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
#ifdef SO_NOSIGPIPE
  int one = 1;
  setsockopt(g_ctrl, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
  tor_main_configuration_set_command_line(g_cfg, g_argc, g_argv);

  pthread_attr_t at;
  pthread_attr_init(&at);
  pthread_attr_setstacksize(&at, 4u << 20);   /* tor wants more than the 512 KB default */
  pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
  pthread_t th;
  int rc = pthread_create(&th, &at, tor_thread, NULL);
  pthread_attr_destroy(&at);
  if (rc != 0) {
    close(g_ctrl); g_ctrl = -1;
    pthread_mutex_unlock(&g_lock);
    set_err(err, "could not start the tor thread");
    return -1;
  }
  g_state = 1;
  pthread_mutex_unlock(&g_lock);
  return 0;
}

/* g_lock held. Sends one GETINFO and copies the reply's value lines into out. 0 on "250 OK". */
static int getinfo(const char *key, char *out, size_t cap) {
  if (g_ctrl < 0) return -1;
  /* drop what a timed-out earlier reply left behind, so replies never get out of step */
  char junk[512];
  while (recv(g_ctrl, junk, sizeof junk, MSG_DONTWAIT) > 0) {}
  char cmd[128];
  int n = snprintf(cmd, sizeof cmd, "GETINFO %s\r\n", key);
  if (n <= 0 || (size_t)n >= sizeof cmd) return -1;
  if (send(g_ctrl, cmd, (size_t)n, 0) != n) return -1;
  size_t len = 0;
  out[0] = 0;
  for (;;) {
    if (len + 1 >= cap) return -1;
    ssize_t r = recv(g_ctrl, out + len, cap - 1 - len, 0);
    if (r <= 0) return -1;
    len += (size_t)r;
    out[len] = 0;
    /* the reply ends with a line "250 OK" (success) or "5xx ..." (error) */
    if (strstr(out, "\r\n250 OK\r\n") || strncmp(out, "250 OK\r\n", 8) == 0) return 0;
    char *last = out;
    for (char *p = strstr(out, "\r\n"); p && p[2]; p = strstr(p + 2, "\r\n")) last = p + 2;
    if (last[0] == '5' && strstr(last, "\r\n")) return -1;
  }
}

int zios_tor_bootstrap(void) {
  pthread_mutex_lock(&g_lock);
  int res = -1;
  if (g_state == 1) {
    char buf[1024];
    res = 0;
    if (getinfo("status/bootstrap-phase", buf, sizeof buf) == 0) {
      char *p = strstr(buf, "PROGRESS=");
      if (p) res = atoi(p + 9);
      if (res < 0) res = 0;
      if (res > 100) res = 100;
    }
  }
  pthread_mutex_unlock(&g_lock);
  return res;
}

int zios_tor_socks_port(void) {
  pthread_mutex_lock(&g_lock);
  int port = 0;
  if (g_state == 1) {
    if (g_socks > 0) {
      port = g_socks;
    } else {
      char buf[512];
      if (getinfo("net/listeners/socks", buf, sizeof buf) == 0) {
        /* 250-net/listeners/socks="127.0.0.1:PORT" */
        char *p = strstr(buf, "127.0.0.1:");
        if (p) port = atoi(p + 10);
        if (port > 0 && port < 65536) g_socks = port; else port = 0;
      }
    }
  }
  pthread_mutex_unlock(&g_lock);
  return port;
}

int zios_tor_state(int *exit_code) {
  pthread_mutex_lock(&g_lock);
  int s = g_state;
  if (exit_code) *exit_code = g_exit;
  pthread_mutex_unlock(&g_lock);
  return s;
}
