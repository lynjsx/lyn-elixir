/*
 * Lyn Elixir zero-dependency SQLite 3 Port Driver.
 * Speaks 4-byte big-endian length-prefixed binary frames over stdin/stdout ({:packet, 4}).
 * Uses sqlite3_prepare_v2 + sqlite3_bind_* for true parameterized queries.
 */

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sqlite3.h>

#define OP_OPEN     1
#define OP_EXEC_RAW 2
#define OP_QUERY    3
#define OP_CLOSE    4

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

static void send_empty_ok(sqlite3 *db) {
    Buf out;
    buf_init(&out);
    buf_u8(&out, 0);
    buf_u32(&out, 0); /* col_count */
    buf_u32(&out, 0); /* row_count */
    buf_i64(&out, db ? (int64_t)sqlite3_changes(db) : 0);
    buf_i64(&out, db ? (int64_t)sqlite3_last_insert_rowid(db) : 0);
    send_frame(&out);
    buf_free(&out);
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
    send_empty_ok(*db_ptr);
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
    int rc = sqlite3_exec(db, sql, NULL, NULL, &errmsg);
    free(sql);
    if (rc != SQLITE_OK) {
        send_error(rc, errmsg ? errmsg : sqlite3_errmsg(db));
        if (errmsg) sqlite3_free(errmsg);
        return;
    }
    send_empty_ok(db);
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

    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        row_count++;
        for (int c = 0; c < col_count; c++) {
            int ct = sqlite3_column_type(stmt, c);
            if (ct == SQLITE_NULL) {
                buf_u8(&rows, TYPE_NULL);
            } else if (ct == SQLITE_INTEGER) {
                buf_u8(&rows, TYPE_INT);
                buf_i64(&rows, (int64_t)sqlite3_column_int64(stmt, c));
            } else if (ct == SQLITE_FLOAT) {
                buf_u8(&rows, TYPE_FLOAT);
                buf_double(&rows, sqlite3_column_double(stmt, c));
            } else if (ct == SQLITE_TEXT) {
                const unsigned char *txt = sqlite3_column_text(stmt, c);
                int nbytes = sqlite3_column_bytes(stmt, c);
                buf_u8(&rows, TYPE_TEXT);
                buf_str(&rows, (const char *)txt, (size_t)nbytes);
            } else if (ct == SQLITE_BLOB) {
                const void *blob = sqlite3_column_blob(stmt, c);
                int nbytes = sqlite3_column_bytes(stmt, c);
                buf_u8(&rows, TYPE_BLOB);
                buf_str(&rows, (const char *)blob, (size_t)nbytes);
            } else {
                buf_u8(&rows, TYPE_NULL);
            }
        }
    }

    if (rc != SQLITE_DONE) {
        const char *err = sqlite3_errmsg(db);
        buf_free(&rows);
        sqlite3_finalize(stmt);
        send_error(rc, err);
        return;
    }

    Buf out;
    buf_init(&out);
    buf_u8(&out, 0);
    buf_u32(&out, (uint32_t)col_count);
    for (int c = 0; c < col_count; c++) {
        const char *cname = sqlite3_column_name(stmt, c);
        if (!cname) cname = "";
        buf_str(&out, cname, strlen(cname));
    }
    buf_u32(&out, row_count);
    buf_bytes(&out, rows.data, rows.len);
    buf_i64(&out, (int64_t)sqlite3_changes(db));
    buf_i64(&out, (int64_t)sqlite3_last_insert_rowid(db));

    buf_free(&rows);
    sqlite3_finalize(stmt);
    send_frame(&out);
    buf_free(&out);
}

int main(void) {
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
            handle_exec_raw(db, req + 1, len - 1);
        } else if (op == OP_QUERY) {
            handle_query(db, req + 1, len - 1);
        } else if (op == OP_CLOSE) {
            if (db) {
                sqlite3_close(db);
                db = NULL;
            }
            send_empty_ok(NULL);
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
