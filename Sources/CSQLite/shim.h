#include <sqlite3.h>

static inline int agc_sqlite3_no_ckpt_on_close(sqlite3 *database, int enabled) {
    return sqlite3_db_config(
        database,
        SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE,
        enabled,
        (int *)0
    );
}
