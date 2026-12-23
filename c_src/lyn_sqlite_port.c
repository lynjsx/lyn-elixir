#define _GNU_SOURCE
/*
 * Lyn Elixir zero-dependency SQLite 3 Port Driver.
 * Speaks 4-byte big-endian length-prefixed binary frames over stdin/stdout ({:packet, 4}).
 * Uses sqlite3_prepare_v2 + sqlite3_bind_* for true parameterized queries.
 */

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <sqlite3.h>

#define OP_OPEN     1
#define OP_EXEC_RAW 2
#define OP_QUERY    3
#define OP_CLOSE    4
#define OP_READ     5
#define OP_TYPED    6

/* The most bytes of rows that a read keeps */
#define MAX_READ_BYTES (32u * 1024 * 1024)

#define TYPE_NULL   0
#define TYPE_INT    1
#define TYPE_FLOAT  2
#define TYPE_TEXT   3
#define TYPE_BLOB   4

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} Buf;

static void buf_init(Buf *b) {
    b->cap = 1024;
    b->len = 0;
    b->data = (uint8_t *)malloc(b->cap);
    if (!b->data) exit(1);
}

static void buf_free(Buf *b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static void buf_reserve(Buf *b, size_t add) {
    if (b->len + add <= b->cap) return;
    size_t ncap = b->cap ? b->cap : 1024;
    while (ncap < b->len + add) ncap *= 2;
    uint8_t *nd = (uint8_t *)realloc(b->data, ncap);
    if (!nd) exit(1);
    b->data = nd;
    b->cap = ncap;
}

static void buf_u8(Buf *b, uint8_t v) {
    buf_reserve(b, 1);
    b->data[b->len++] = v;
}

static void buf_u32(Buf *b, uint32_t v) {
    buf_reserve(b, 4);
    b->data[b->len++] = (uint8_t)((v >> 24) & 0xFF);
    b->data[b->len++] = (uint8_t)((v >> 16) & 0xFF);
    b->data[b->len++] = (uint8_t)((v >> 8) & 0xFF);
    b->data[b->len++] = (uint8_t)(v & 0xFF);
}

static void buf_i64(Buf *b, int64_t v) {
    uint64_t u = (uint64_t)v;
    buf_reserve(b, 8);
    for (int i = 7; i >= 0; i--) {
        b->data[b->len++] = (uint8_t)((u >> (i * 8)) & 0xFF);
    }
}

static void buf_double(Buf *b, double d) {
    uint64_t u = 0;
    memcpy(&u, &d, sizeof(u));
    buf_i64(b, (int64_t)u);
}

static void buf_bytes(Buf *b, const void *ptr, size_t n) {
    if (n == 0) return;
    buf_reserve(b, n);
    memcpy(b->data + b->len, ptr, n);
    b->len += n;
}

static void buf_str(Buf *b, const char *s, size_t n) {
    buf_u32(b, (uint32_t)n);
    buf_bytes(b, s, n);
}

static uint32_t rd_u32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static int64_t rd_i64(const uint8_t *p) {
    uint64_t u = 0;
    for (int i = 0; i < 8; i++) {
        u = (u << 8) | (uint64_t)p[i];
    }
    return (int64_t)u;
}

static double rd_double(const uint8_t *p) {
    uint64_t u = (uint64_t)rd_i64(p);
    double d = 0.0;
    memcpy(&d, &u, sizeof(d));
    return d;
}

static int read_exact(int fd, uint8_t *buf, size_t n) {
    size_t got = 0;
    while (got < n) {
        ssize_t r = read(fd, buf + got, n - got);
        if (r == 0) return 0; /* EOF */
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        got += (size_t)r;
    }
    return 1;
}

static int write_exact(int fd, const uint8_t *buf, size_t n) {
    size_t sent = 0;
    while (sent < n) {
        ssize_t w = write(fd, buf + sent, n - sent);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        sent += (size_t)w;
    }
    return 0;
}

static int send_frame(const Buf *b) {
    uint8_t hdr[4];
    uint32_t len = (uint32_t)b->len;
    hdr[0] = (uint8_t)((len >> 24) & 0xFF);
    hdr[1] = (uint8_t)((len >> 16) & 0xFF);
    hdr[2] = (uint8_t)((len >> 8) & 0xFF);
    hdr[3] = (uint8_t)(len & 0xFF);
    if (write_exact(STDOUT_FILENO, hdr, 4) != 0) return -1;
    if (len > 0 && write_exact(STDOUT_FILENO, b->data, len) != 0) return -1;
    return 0;
}

static void send_error(int code, const char *msg) {
    Buf out;
    buf_init(&out);
    buf_u8(&out, 1);
    buf_u32(&out, (uint32_t)code);
    size_t mlen = msg ? strlen(msg) : 0;
    buf_str(&out, msg ? msg : "", mlen);
    send_frame(&out);
    buf_free(&out);
}

/*
 * SQLite keeps the counts of the last INSERT, UPDATE or DELETE, also after a read or a CREATE TABLE. `before`
 * is sqlite3_total_changes() from before the statement: if it didn't move, this statement changed nothing.
 */
static void buf_counts(Buf *out, sqlite3 *db, int before) {
    int changed = db && sqlite3_total_changes(db) != before;
    buf_i64(out, changed ? (int64_t)sqlite3_changes(db) : 0);
    buf_i64(out, changed ? (int64_t)sqlite3_last_insert_rowid(db) : 0);
}

static void send_empty_ok(sqlite3 *db, int before) {
    Buf out;
    buf_init(&out);
    buf_u8(&out, 0);
    buf_u32(&out, 0); /* col_count */
    buf_u32(&out, 0); /* row_count */
    buf_counts(&out, db, before);
    send_frame(&out);
    buf_free(&out);
}

static int replaced = 0;

/*
 * Whether the file at the path is still the one that is open. A backup that is moved into its place leaves the connection
 * with the old file, which nobody can find any more: what is written there is lost. Asked before each statement outside of a
 * transaction. When there is another file, the answer is REPLACED, and the caller opens a new connection. When there is none,
 * the statement fails: nothing is written, and no empty database is made in its place.
 */
#define REPLACED (-3)

static int still_there(sqlite3 **db_ptr) {
    int moved = 0;
    if (!replaced) {
        if (!*db_ptr || !sqlite3_get_autocommit(*db_ptr)) return 1;
        if (sqlite3_file_control(*db_ptr, "main", SQLITE_FCNTL_HAS_MOVED, &moved) != SQLITE_OK || !moved) return 1;
        const char *path = sqlite3_db_filename(*db_ptr, "main");
        struct stat st;
        if (!path || stat(path, &st) != 0) {
            send_error(SQLITE_CANTOPEN, "The database file isn't there any more");
            return 0;
        }
        /* The old file's -wal has the name that the new one's gets. Emptied, it can't be taken for that */
        sqlite3_wal_checkpoint_v2(*db_ptr, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
        sqlite3_close(*db_ptr);
        *db_ptr = NULL;
        replaced = 1;
    }
    send_error(REPLACED, "The database file was replaced by another one");
    return 0;
}

static void handle_open(sqlite3 **db_ptr, const uint8_t *req, size_t len) {
    if (len < 5) {
        send_error(SQLITE_MISUSE, "Invalid OPEN frame");
        return;
    }
    uint32_t plen = rd_u32(req);
    if (4 + (size_t)plen + 1 > len) {
        send_error(SQLITE_MISUSE, "Truncated path in OPEN");
        return;
    }
    const char *path_bytes = (const char *)(req + 4);
    uint8_t wal = req[4 + plen];

    if (memchr(path_bytes, 0, plen) != NULL) {
        send_error(SQLITE_MISUSE, "Database path contains NUL byte");
        return;
    }

    char *path = (char *)malloc(plen + 1);
    if (!path) exit(1);
    memcpy(path, path_bytes, plen);
    path[plen] = '\0';

    if (*db_ptr) {
        sqlite3_close(*db_ptr);
        *db_ptr = NULL;
    }

    int flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE;
    if (strncmp(path, "file:", 5) == 0) {
        flags |= SQLITE_OPEN_URI;
    }
    int rc = sqlite3_open_v2(path, db_ptr, flags, NULL);
    free(path);
    replaced = 0;
    if (rc != SQLITE_OK) {
        const char *err = *db_ptr ? sqlite3_errmsg(*db_ptr) : "Failed to open SQLite database";
        send_error(rc, err);
        if (*db_ptr) {
            sqlite3_close(*db_ptr);
            *db_ptr = NULL;
        }
        return;
    }

    sqlite3_busy_timeout(*db_ptr, 5000);
    char *errmsg = NULL;
    sqlite3_exec(*db_ptr, "PRAGMA foreign_keys = ON;", NULL, NULL, &errmsg);
    if (errmsg) { sqlite3_free(errmsg); errmsg = NULL; }
    if (wal) {
        sqlite3_exec(*db_ptr, "PRAGMA journal_mode = WAL;", NULL, NULL, &errmsg);
        if (errmsg) { sqlite3_free(errmsg); errmsg = NULL; }
    }
    send_empty_ok(*db_ptr, sqlite3_total_changes(*db_ptr));
}

/*
 * A limit on how long a statement may run. It is kept here, where the statement runs: a caller that only stopped
 * waiting would leave it running, with the database locked, and get its late answer for the next statement. The app's own
 * statements have STATEMENT_MS.
 */
#define STATEMENT_MS 30000

static double deadline = 0;
static int timed_out = 0;

static double now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec * 1000.0 + (double)t.tv_nsec / 1000000.0;
}

static int out_of_time(void *unused) {
    (void)unused;
    timed_out = now_ms() > deadline;
    return timed_out;
}

static void limit_time(sqlite3 *db, uint32_t ms) {
    timed_out = 0;
    if (ms == 0) return;
    deadline = now_ms() + (double)ms;
    sqlite3_progress_handler(db, 1000, out_of_time, NULL);
}

static void lift_limit(sqlite3 *db) {
    sqlite3_progress_handler(db, 0, NULL, NULL);
}

static void send_db_error(sqlite3 *db, int rc, uint32_t ms) {
    if (rc == SQLITE_INTERRUPT && timed_out) {
        char msg[80];
        snprintf(msg, sizeof(msg), "Stopped: it ran longer than %g second(s)", (double)ms / 1000.0);
        send_error(rc, msg);
    } else {
        send_error(rc, sqlite3_errmsg(db));
    }
}

static void handle_exec_raw(sqlite3 *db, const uint8_t *req, size_t len) {
    if (!db) { send_error(SQLITE_MISUSE, "Database not open"); return; }
    if (len < 4) { send_error(SQLITE_MISUSE, "Invalid EXEC_RAW frame"); return; }
    uint32_t slen = rd_u32(req);
    if (4 + (size_t)slen > len) { send_error(SQLITE_MISUSE, "Truncated SQL"); return; }
    if (memchr(req + 4, 0, slen) != NULL) {
        send_error(SQLITE_MISUSE, "SQL contains NUL byte");
        return;
    }
    char *sql = (char *)malloc(slen + 1);
    if (!sql) exit(1);
    memcpy(sql, req + 4, slen);
    sql[slen] = '\0';

    char *errmsg = NULL;
    int before = sqlite3_total_changes(db);
    limit_time(db, STATEMENT_MS);
    int rc = sqlite3_exec(db, sql, NULL, NULL, &errmsg);
    lift_limit(db);
    free(sql);
    if (rc != SQLITE_OK) {
        if (timed_out) send_db_error(db, rc, STATEMENT_MS);
        else send_error(rc, errmsg ? errmsg : sqlite3_errmsg(db));
        if (errmsg) sqlite3_free(errmsg);
        return;
    }
    send_empty_ok(db, before);
}

/*
 * SQL that somebody typed in Studio's SQL Runner: stopped after `ms`, and a transaction that it leaves open is rolled back,
 * all in one step. What the app writes next would be part of it otherwise, and never be stored.
 */
#define LEFT_OPEN (-4)

static void handle_typed(sqlite3 *db, const uint8_t *req, size_t len) {
    if (!db) { send_error(SQLITE_MISUSE, "Database not open"); return; }
    if (len < 8) { send_error(SQLITE_MISUSE, "Invalid TYPED frame"); return; }
    uint32_t ms = rd_u32(req), slen = rd_u32(req + 4);
    if (8 + (size_t)slen > len) { send_error(SQLITE_MISUSE, "Truncated SQL"); return; }
    if (memchr(req + 8, 0, slen) != NULL) { send_error(SQLITE_MISUSE, "SQL contains NUL byte"); return; }
    char *sql = (char *)malloc((size_t)slen + 1);
    if (!sql) exit(1);
    memcpy(sql, req + 8, slen);
    sql[slen] = '\0';

    int was_open = !sqlite3_get_autocommit(db); /* the app's, which ends it itself */
    int before = sqlite3_total_changes(db);
    char *errmsg = NULL;
    limit_time(db, ms);
    int rc = sqlite3_exec(db, sql, NULL, NULL, &errmsg);
    lift_limit(db);
    free(sql);
    int left_open = !was_open && !sqlite3_get_autocommit(db);
    if (left_open) sqlite3_exec(db, "ROLLBACK", NULL, NULL, NULL);
    if (rc != SQLITE_OK && timed_out) {
        send_db_error(db, rc, ms);
    } else if (rc != SQLITE_OK) {
        send_error(rc, errmsg ? errmsg : sqlite3_errmsg(db));
    } else if (left_open) {
        send_error(LEFT_OPEN, "Nothing was kept: this began a transaction and didn't end it, so it was rolled back");
    } else {
        send_empty_ok(db, before);
    }
    if (errmsg) sqlite3_free(errmsg);
}

static int only_blanks_after(sqlite3 *db, const char *sql, const char *end) {
    while (sql < end) {
        sqlite3_stmt *next = NULL;
        const char *tail = NULL;
        int rc = sqlite3_prepare_v2(db, sql, (int)(end - sql), &next, &tail);
        if (rc != SQLITE_OK || next) {
            sqlite3_finalize(next);
            return 0;
        }
        if (!tail || tail <= sql) break;
        sql = tail; /* a lone ';' */
    }
    return 1;
}

static void buf_columns(Buf *out, sqlite3_stmt *stmt, int col_count) {
    buf_u32(out, (uint32_t)col_count);
    for (int c = 0; c < col_count; c++) {
        const char *cname = sqlite3_column_name(stmt, c);
        if (!cname) cname = "";
        buf_str(out, cname, strlen(cname));
    }
}

static void buf_row(Buf *rows, sqlite3_stmt *stmt, int col_count) {
    for (int c = 0; c < col_count; c++) {
        int ct = sqlite3_column_type(stmt, c);
        if (ct == SQLITE_INTEGER) {
            buf_u8(rows, TYPE_INT);
            buf_i64(rows, (int64_t)sqlite3_column_int64(stmt, c));
        } else if (ct == SQLITE_FLOAT) {
            buf_u8(rows, TYPE_FLOAT);
            buf_double(rows, sqlite3_column_double(stmt, c));
        } else if (ct == SQLITE_TEXT) {
            const unsigned char *txt = sqlite3_column_text(stmt, c);
            int nbytes = sqlite3_column_bytes(stmt, c);
            buf_u8(rows, TYPE_TEXT);
            buf_str(rows, (const char *)txt, (size_t)nbytes);
        } else if (ct == SQLITE_BLOB) {
            const void *blob = sqlite3_column_blob(stmt, c);
            int nbytes = sqlite3_column_bytes(stmt, c);
            buf_u8(rows, TYPE_BLOB);
            buf_str(rows, (const char *)blob, (size_t)nbytes);
        } else {
            buf_u8(rows, TYPE_NULL);
        }
    }
}

static void handle_query(sqlite3 *db, const uint8_t *req, size_t len) {
    if (!db) { send_error(SQLITE_MISUSE, "Database not open"); return; }
    if (len < 8) { send_error(SQLITE_MISUSE, "Invalid QUERY frame"); return; }
    size_t pos = 0;
    uint32_t slen = rd_u32(req + pos); pos += 4;
    if (pos + slen + 4 > len) { send_error(SQLITE_MISUSE, "Truncated SQL"); return; }
    const char *sql_bytes = (const char *)(req + pos);
    pos += slen;

    if (memchr(sql_bytes, 0, slen) != NULL) {
        send_error(SQLITE_MISUSE, "SQL contains NUL byte");
        return;
    }

    uint32_t param_count = rd_u32(req + pos); pos += 4;

    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(db, sql_bytes, (int)slen, &stmt, NULL);
    if (rc != SQLITE_OK) {
        send_error(rc, sqlite3_errmsg(db));
        return;
    }

    for (uint32_t i = 1; i <= param_count; i++) {
        if (pos >= len) {
            sqlite3_finalize(stmt);
            send_error(SQLITE_MISUSE, "Truncated parameter list");
            return;
        }
        uint8_t ptype = req[pos++];
        if (ptype == TYPE_NULL) {
            rc = sqlite3_bind_null(stmt, (int)i);
        } else if (ptype == TYPE_INT) {
            if (pos + 8 > len) { sqlite3_finalize(stmt); send_error(SQLITE_MISUSE, "Truncated int"); return; }
            int64_t iv = rd_i64(req + pos); pos += 8;
            rc = sqlite3_bind_int64(stmt, (int)i, iv);
        } else if (ptype == TYPE_FLOAT) {
            if (pos + 8 > len) { sqlite3_finalize(stmt); send_error(SQLITE_MISUSE, "Truncated float"); return; }
            double dv = rd_double(req + pos); pos += 8;
            rc = sqlite3_bind_double(stmt, (int)i, dv);
        } else if (ptype == TYPE_TEXT) {
            if (pos + 4 > len) { sqlite3_finalize(stmt); send_error(SQLITE_MISUSE, "Truncated text len"); return; }
            uint32_t tlen = rd_u32(req + pos); pos += 4;
            if (pos + tlen > len) { sqlite3_finalize(stmt); send_error(SQLITE_MISUSE, "Truncated text"); return; }
            rc = sqlite3_bind_text(stmt, (int)i, (const char *)(req + pos), (int)tlen, SQLITE_TRANSIENT);
            pos += tlen;
        } else if (ptype == TYPE_BLOB) {
            if (pos + 4 > len) { sqlite3_finalize(stmt); send_error(SQLITE_MISUSE, "Truncated blob len"); return; }
            uint32_t blen = rd_u32(req + pos); pos += 4;
            if (pos + blen > len) { sqlite3_finalize(stmt); send_error(SQLITE_MISUSE, "Truncated blob"); return; }
            rc = sqlite3_bind_blob(stmt, (int)i, req + pos, (int)blen, SQLITE_TRANSIENT);
            pos += blen;
        } else {
            sqlite3_finalize(stmt);
            send_error(SQLITE_MISUSE, "Unknown parameter type");
            return;
        }
        if (rc != SQLITE_OK) {
            sqlite3_finalize(stmt);
            send_error(rc, sqlite3_errmsg(db));
            return;
        }
    }

    int col_count = sqlite3_column_count(stmt);
    Buf rows;
    buf_init(&rows);
    uint32_t row_count = 0;

    int before = sqlite3_total_changes(db);

    limit_time(db, STATEMENT_MS);
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        row_count++;
        buf_row(&rows, stmt, col_count);
    }
    lift_limit(db);

    if (rc != SQLITE_DONE) {
        buf_free(&rows);
        send_db_error(db, rc, STATEMENT_MS);
        sqlite3_finalize(stmt);
        return;
    }

    Buf out;
    buf_init(&out);
    buf_u8(&out, 0);
    buf_columns(&out, stmt, col_count);
    buf_u32(&out, row_count);
    buf_bytes(&out, rows.data, rows.len);
    buf_counts(&out, db, before);

    buf_free(&rows);
    sqlite3_finalize(stmt);
    send_frame(&out);
    buf_free(&out);
}

static int query_only(sqlite3 *db) {
    sqlite3_stmt *stmt = NULL;
    int on = 0;
    if (sqlite3_prepare_v2(db, "PRAGMA query_only", -1, &stmt, NULL) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW) {
        on = sqlite3_column_int(stmt, 0);
    }
    sqlite3_finalize(stmt);
    return on;
}

/*
 * One statement that only reads, for Studio's SQL Runner: SQLite refuses it when it writes (query_only, for this one
 * statement: the app's own come before or after it, never in between). It keeps the first `keep` rows, counts the
 * others, and stops after `ms`. The two counts at the end are the number of rows it read, and 0.
 */
static void handle_read(sqlite3 *db, const uint8_t *req, size_t len) {
    if (!db) { send_error(SQLITE_MISUSE, "Database not open"); return; }
    if (len < 12) { send_error(SQLITE_MISUSE, "Invalid READ frame"); return; }
    uint32_t keep = rd_u32(req);
    uint32_t ms = rd_u32(req + 4);
    uint32_t slen = rd_u32(req + 8);
    const char *sql = (const char *)(req + 12);
    if (12 + (size_t)slen > len) { send_error(SQLITE_MISUSE, "Truncated SQL"); return; }
    if (memchr(sql, 0, slen) != NULL) { send_error(SQLITE_MISUSE, "SQL contains NUL byte"); return; }

    int was = query_only(db);
    sqlite3_exec(db, "PRAGMA query_only = ON", NULL, NULL, NULL);
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    int64_t count = 0;
    uint32_t kept = 0;
    int col_count = 0;
    const char *problem = NULL;
    Buf rows;
    buf_init(&rows);
    int rc = sqlite3_prepare_v2(db, sql, (int)slen, &stmt, &tail);
    if (rc == SQLITE_OK && !stmt) {
        problem = "There is no SQL statement to run";
    } else if (rc == SQLITE_OK && !only_blanks_after(db, tail, sql + slen)) {
        problem = "One statement at a time: there is more SQL after the first one";
    } else if (rc == SQLITE_OK && sqlite3_bind_parameter_count(stmt) > 0) {
        problem = "The statement has parameters, but no values were given";
    } else if (rc == SQLITE_OK && !sqlite3_stmt_readonly(stmt)) {
        problem = "This statement writes to the database";
    } else if (rc == SQLITE_OK) {
        col_count = sqlite3_column_count(stmt);
        limit_time(db, ms);
        while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
            count++;
            if (kept < keep) {
                kept++;
                buf_row(&rows, stmt, col_count);
                if (rows.len > MAX_READ_BYTES) {
                    problem = "The rows are larger than 32 MB: select fewer columns, or fewer rows";
                    break;
                }
            }
        }
        lift_limit(db);
    }

    if (problem) {
        send_error(SQLITE_MISUSE, problem);
    } else if (rc != SQLITE_DONE) {
        send_db_error(db, rc, ms);
    } else {
        Buf out;
        buf_init(&out);
        buf_u8(&out, 0);
        buf_columns(&out, stmt, col_count);
        buf_u32(&out, kept);
        buf_bytes(&out, rows.data, rows.len);
        buf_i64(&out, count);
        buf_i64(&out, 0);
        send_frame(&out);
        buf_free(&out);
    }
    buf_free(&rows);
    sqlite3_finalize(stmt);
    if (!was) sqlite3_exec(db, "PRAGMA query_only = OFF", NULL, NULL, NULL);
}

/*
 * Locks on files for Lyn.Dev.Activity, which Elixir has none of. The system gives a lock back when the process that holds
 * it is gone, whatever ended it; this program ends when Elixir closes its standard input, or is gone itself.
 *
 *   --lock FILE MS   makes FILE (0600) when it isn't there and locks it, waiting at most MS milliseconds
 *   --mark FILE      makes FILE, which mustn't be there, locks it and writes a byte: an empty one isn't locked yet
 *                    Both answer `1` (locked) or `0`, and hold the lock until they are sent a byte (answer: `2`)
 *   --held FILE...   one letter for each: `h` somebody holds it, `d` nobody does any more, `n` not locked yet, `g` gone
 */
static int answer(char c) {
    return write_exact(STDOUT_FILENO, (const uint8_t *)&c, 1) == 0 ? 0 : 1;
}

static int hold(const char *file, int mark, long wait_ms) {
    int fd = open(file, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (mark ? O_EXCL : 0), 0600);
    if (fd < 0) return answer('0');
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    while (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        /* (by the clock: on a busy computer a nap takes longer than it says) */
        clock_gettime(CLOCK_MONOTONIC, &now);
        if ((now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000 >= wait_ms) return answer('0');
        struct timespec pause = {0, 5000000};
        nanosleep(&pause, NULL);
    }
    if (mark && write_exact(fd, (const uint8_t *)"1", 1) != 0) return answer('0');
    if (answer('1') != 0) return 1;
    uint8_t byte;
    if (read_exact(STDIN_FILENO, &byte, 1) <= 0) return 0;
    close(fd);
    return answer('2');
}

static char held(const char *file) {
    struct stat st;
    int fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 'g';
    char state = 'h';
    if (flock(fd, LOCK_SH | LOCK_NB) == 0) {
        state = 'g';
        /* (the file may have been taken away between opening and locking it) */
        if (fstat(fd, &st) == 0 && st.st_nlink > 0) state = st.st_size > 0 ? 'd' : 'n';
    }
    close(fd);
    return state;
}

/*
 * Linux's sandbox for a demo of Lyn Studio's Online Explorer (Lyn.Ui.RemoteDemo; macOS has sandbox-exec for that):
 *
 *   --confined PATH... -x PROGRAM... -- PROGRAM ARGUMENT...
 *
 * starts PROGRAM so that it, and all it starts, reads only what is below the PATHs, starts only the PROGRAMs, and
 * writes no file (Landlock, Linux 5.13 or newer); and makes no connection of any kind, changes no file's mode or owner,
 * and has no say over other programs (a filter of system calls). There is no way back out of either. Where the system
 * can't do that, nothing is started: exit code CANT_CONFINE, and why.
 */
#define CANT_CONFINE 77

#if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__))
#include <elf.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <sys/prctl.h>
#include <sys/syscall.h>

/* (newer than some systems' headers; these have one number everywhere) */
enum { PIDFD_SEND_SIGNAL = 424, IO_URING_SETUP, IO_URING_ENTER, IO_URING_REGISTER, PIDFD_OPEN = 434, OPENAT2 = 437, PIDFD_GETFD,
       LANDLOCK_CREATE_RULESET = 444, LANDLOCK_ADD_RULE, LANDLOCK_RESTRICT_SELF, FCHMODAT2 = 452 };
enum { MAY_EXECUTE = 1 << 0, MAY_WRITE = 1 << 1, MAY_READ = 1 << 2, MAY_LIST = 1 << 3, FIRST_VERSION = (1 << 13) - 1, TRUNCATE = 1 << 14 };
struct handled { uint64_t access; };
struct beneath { uint64_t allowed; int32_t parent; } __attribute__((packed));

/* What isn't there needs no rule */
static int allow(int set, const char *path, uint64_t rights) {
    struct stat st;
    struct beneath one = {rights, open(path, O_PATH | O_CLOEXEC)};
    if (one.parent < 0) return 0;
    if (fstat(one.parent, &st) == 0 && S_ISDIR(st.st_mode)) one.allowed |= MAY_LIST;
    long failed = syscall(LANDLOCK_ADD_RULE, set, 1, &one, 0);
    close(one.parent);
    return failed ? -1 : 0;
}

/* The program and what the system loads it with (ld-linux.so, or musl's) */
static int allow_program(int set, const char *path) {
    Elf64_Ehdr head;
    int fd = open(path, O_RDONLY | O_CLOEXEC), failed = allow(set, path, MAY_READ | MAY_EXECUTE);
    if (fd < 0) return -1;
    if (pread(fd, &head, sizeof(head), 0) == (ssize_t)sizeof(head) && memcmp(head.e_ident, ELFMAG, SELFMAG) == 0) {
        for (int i = 0; i < head.e_phnum; i++) {
            Elf64_Phdr part;
            char loader[4096] = {0};
            if (pread(fd, &part, sizeof(part), (off_t)(head.e_phoff + (uint64_t)i * head.e_phentsize)) != (ssize_t)sizeof(part)) break;
            if (part.p_type != PT_INTERP || part.p_filesz >= sizeof(loader)) continue;
            if (pread(fd, loader, part.p_filesz, (off_t)part.p_offset) == (ssize_t)part.p_filesz)
                failed |= allow(set, loader, MAY_READ | MAY_EXECUTE);
        }
    }
    close(fd);
    return failed;
}

/* System calls that a page needs none of: connections (io_uring makes them too), files' modes and owners (Landlock
 * doesn't look at those), code in memory that is loaded like a file, other programs, and the system itself */
static const int REFUSED[] = {
    SYS_socket, IO_URING_SETUP, IO_URING_ENTER, IO_URING_REGISTER,
    SYS_fchmod, SYS_fchmodat, SYS_fchown, SYS_fchownat, SYS_utimensat, SYS_truncate, SYS_ftruncate,
    SYS_setxattr, SYS_lsetxattr, SYS_fsetxattr, SYS_removexattr, SYS_lremovexattr, SYS_fremovexattr,
    SYS_memfd_create, OPENAT2, SYS_name_to_handle_at, SYS_open_by_handle_at,
    SYS_kill, SYS_tkill, SYS_rt_sigqueueinfo, SYS_rt_tgsigqueueinfo, PIDFD_OPEN, PIDFD_SEND_SIGNAL, PIDFD_GETFD,
    SYS_ptrace, SYS_process_vm_readv, SYS_process_vm_writev, SYS_unshare, SYS_setns, SYS_mount, SYS_umount2, SYS_pivot_root, SYS_chroot,
    SYS_bpf, SYS_perf_event_open, SYS_userfaultfd, SYS_add_key, SYS_request_key, SYS_keyctl, SYS_shmget, SYS_msgget, SYS_semget,
    FCHMODAT2,
#if defined(__x86_64__)
    SYS_chmod, SYS_chown, SYS_lchown, SYS_utime, SYS_utimes, SYS_futimesat, SYS_creat,
#endif
};

/* What fcntl does to other programs: a file can be told to signal one of them. The rest of it is needed. */
#define SET_OWNER 8
#define SET_SIGNAL 10
#define SET_OWNER_EX 15

static int refuse_calls(void) {
    struct sock_filter rules[sizeof(REFUSED) / sizeof(*REFUSED) + 32];
    unsigned short n = 0;
#if defined(__x86_64__)
    const uint32_t here = AUDIT_ARCH_X86_64;
#else
    const uint32_t here = AUDIT_ARCH_AARCH64;
#endif
#define RULE(code, k, yes, no) rules[n++] = (struct sock_filter)BPF_JUMP((code), (uint32_t)(k), (yes), (no))
    const uint8_t left = (uint8_t)(sizeof(REFUSED) / sizeof(*REFUSED));
    RULE(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch), 0, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, here, 1, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
    RULE(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr), 0, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SYS_fcntl, 0, 6);
    RULE(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[1]), 0, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SET_OWNER, 3, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SET_SIGNAL, 2, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SET_OWNER_EX, 1, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
    /* A signal to a thread of its own (abort, Erlang's schedulers), and to nobody else's. (The program keeps this one's
     * number, as nothing forks between here and it.) */
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SYS_tgkill, 0, 4);
    RULE(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0]), 0, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, getpid(), 0, 1);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
    /* (the same calls under other numbers: x32) */
    RULE(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, left + 1, 0);
    for (uint8_t i = 0; i < left; i++) RULE(BPF_JMP | BPF_JEQ | BPF_K, REFUSED[i], left - i, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#undef RULE
    struct sock_fprog all = {.len = n, .filter = rules};
    return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &all);
}

static const char *confine(int argc, char **argv, int *program) {
    static char why[256];
    long version = syscall(LANDLOCK_CREATE_RULESET, NULL, 0, 1);
    if (version < 1) return "this Linux has no Landlock (it needs 5.13 or newer, with Landlock turned on)";
    struct handled all = {FIRST_VERSION | (version >= 3 ? TRUNCATE : 0)};
    int set = (int)syscall(LANDLOCK_CREATE_RULESET, &all, sizeof(all), 0), failed = set < 0, programs = 0, i = 2;
    for (; i < argc && strcmp(argv[i], "--") != 0; i++) {
        if (strcmp(argv[i], "-x") == 0) programs = 1;
        else failed |= programs ? allow_program(set, argv[i]) : allow(set, argv[i], MAY_READ);
    }
    *program = i + 1;
    failed |= allow(set, "/dev/null", MAY_READ | MAY_WRITE);
    if (failed || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 || syscall(LANDLOCK_RESTRICT_SELF, set, 0) != 0 || refuse_calls() != 0) {
        snprintf(why, sizeof(why), "Linux says: %s", strerror(errno));
        return why;
    }
    close(set);
    return NULL;
}
#else
static const char *confine(int argc, char **argv, int *program) {
    (void)argc; (void)argv; (void)program;
    return "Lyn knows no way to do that on this system";
}
#endif

static int confined(int argc, char **argv) {
    int program = argc;
    const char *why = confine(argc, argv, &program);
    if (!why && program < argc) {
        execv(argv[program], argv + program);
        why = strerror(errno);
    }
    fprintf(stderr, "Lyn doesn't run this demo, because it can't keep it from your files and the network: %s\n", why ? why : "no program");
    return CANT_CONFINE;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--confined") == 0) return confined(argc, argv);
    if (argc == 4 && strcmp(argv[1], "--lock") == 0) return hold(argv[2], 0, strtol(argv[3], NULL, 10));
    if (argc == 3 && strcmp(argv[1], "--mark") == 0) return hold(argv[2], 1, 500);
    if (argc > 1 && strcmp(argv[1], "--held") == 0) {
        for (int i = 2; i < argc; i++) if (answer(held(argv[i])) != 0) return 1;
        return 0;
    }

    sqlite3 *db = NULL;
    uint8_t hdr[4];

    for (;;) {
        int r = read_exact(STDIN_FILENO, hdr, 4);
        if (r <= 0) break;
        uint32_t len = rd_u32(hdr);
        if (len == 0 || len > 64 * 1024 * 1024) {
            send_error(SQLITE_MISUSE, "Invalid frame length");
            break;
        }
        uint8_t *req = (uint8_t *)malloc(len);
        if (!req) exit(1);
        if (read_exact(STDIN_FILENO, req, len) <= 0) {
            free(req);
            break;
        }

        uint8_t op = req[0];
        if (op == OP_OPEN) {
            handle_open(&db, req + 1, len - 1);
        } else if (op == OP_EXEC_RAW) {
            if (still_there(&db)) handle_exec_raw(db, req + 1, len - 1);
        } else if (op == OP_QUERY) {
            if (still_there(&db)) handle_query(db, req + 1, len - 1);
        } else if (op == OP_READ) {
            if (still_there(&db)) handle_read(db, req + 1, len - 1);
        } else if (op == OP_TYPED) {
            if (still_there(&db)) handle_typed(db, req + 1, len - 1);
        } else if (op == OP_CLOSE) {
            if (db) {
                sqlite3_close(db);
                db = NULL;
            }
            send_empty_ok(NULL, 0);
            free(req);
            break;
        } else {
            send_error(SQLITE_MISUSE, "Unknown opcode");
        }
        free(req);
    }

    if (db) sqlite3_close(db);
    return 0;
}
