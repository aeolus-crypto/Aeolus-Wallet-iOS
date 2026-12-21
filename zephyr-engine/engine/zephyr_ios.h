/*
 * C interface to zephyr-cpp's monero_wallet_full.
 *
 * Returned char* are owned by the caller; release with zios_free(), which zeroes them first.
 * Failing calls return NULL / 0 / -1 and set *err (free with zios_free).
 * A zios_wallet* is not thread-safe: run every call on one serial queue.
 */
#ifndef ZEPHYR_IOS_H
#define ZEPHYR_IOS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct zios_wallet zios_wallet;

char* zios_selftest(int verbose);

char* zios_diag_keys(void);

const char* zios_version(void);

void zios_free(char* s);

void zios_free_bytes(uint8_t* p, size_t len);

/* Never raise the level above 0 in a release build: the core can log transaction details. */
void zios_configure_logging(const char* path, int console);
void zios_set_log_level(int level);

zios_wallet* zios_wallet_create(const char* config_json, char** err);

zios_wallet* zios_wallet_open(const char* path, const char* password, int network_type, char** err);

zios_wallet* zios_wallet_open_data(const char* password, int network_type,
                                   const uint8_t* keys, size_t keys_len,
                                   const uint8_t* cache, size_t cache_len, char** err);

int zios_wallet_get_data(zios_wallet* w, const char* password,
                         uint8_t** keys, size_t* keys_len,
                         uint8_t** cache, size_t* cache_len, char** err);

char* zios_wallet_primary_address(zios_wallet* w, char** err);
char* zios_wallet_mnemonic(zios_wallet* w, char** err);

/* The wallet is freed even on failure. */
int zios_wallet_close(zios_wallet* w, int save, char** err);

/* Callbacks must return quickly and must not call into the wallet. */
typedef struct {
  void* ctx;
  void (*on_progress)(void* ctx, uint64_t height, uint64_t start_height, uint64_t end_height, double percent);
  void (*on_balances)(void* ctx, const char* balance, const char* unlocked, const char* asset);
  /* spent: 0 received, 1 spent. height: -1 when unknown. txid may be NULL. */
  void (*on_output)(void* ctx, int spent, int64_t height, const char* txid);
} zios_listener;

/* Only call while no sync runs. */
int zios_wallet_set_listener(zios_wallet* w, const zios_listener* l, char** err);

/* The caller checks the host allowlist. */
int zios_wallet_set_daemon(zios_wallet* w, const char* uri, const char* user, const char* pass, char** err);

char* zios_wallet_sync(zios_wallet* w, char** err);

/* The only call that may run on another thread during a sync. */
void zios_wallet_stop_syncing(zios_wallet* w);

char* zios_wallet_info(zios_wallet* w, char** err);

char* zios_wallet_create_subaddress(zios_wallet* w, const char* label, int min_count, char** err);

char* zios_wallet_balances(zios_wallet* w, char** err);

char* zios_wallet_tx_history(zios_wallet* w, char** err);

char* zios_wallet_reserve_info(zios_wallet* w, char** err);

/* prepare builds and signs without broadcasting; relay broadcasts it once; discard drops it.
 * The caller must enforce the send PIN and review timeout before relaying. */
char* zios_wallet_prepare_txs(zios_wallet* w, const char* page_json, int sweep, char** err);
char* zios_wallet_relay_prepared(zios_wallet* w, char** err);
void zios_wallet_discard_prepared(zios_wallet* w);

char* zios_wallet_rescan(zios_wallet* w, uint64_t height, char** err);

/* 1 valid, 0 invalid with *reason set (free with zios_free). */
int zios_validate_address(const char* address, int network_type, char** reason);

/* Idempotent: 0 = running, -1 with *err. */
int zios_tor_start(const char* data_dir, char** err);
/* 0..100, or -1 when tor is not running. */
int zios_tor_bootstrap(void);
/* 0 until known. */
int zios_tor_socks_port(void);
/* 0 never started, 1 running, 2 exited. */
int zios_tor_state(int* exit_code);

#ifdef __cplusplus
}
#endif

#endif
