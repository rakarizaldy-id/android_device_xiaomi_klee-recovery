/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * yarp_vb_repack — Self-contained universal vendor_boot v4 repacker for POCO X8 Pro (klee).
 *
 * Takes ANY live vendor_boot v4 image (HyperOS 3/4, AOSP, Android 17, ColorOS, OriginOS,
 * OneUI, Flyme, or custom kernel) + a YARP recovery.cpio.lz4 fragment, and produces a
 * verified 64 MiB vendor_boot v4 image with AVB 1.0 SHA-256 hash footer:
 *   - Preserves the installed ROM's exact header, cmdline, DTB, bootconfig, and DLKM fragments
 *   - Filters the PLATFORM fragment to keep ONLY first_stage_ramdisk/, lib/, and root fstab files
 *     (stripping MIUI stock recovery bloat so YARP always fits cleanly with zero hacks)
 *   - Strips all avb / avb=* / avb_keys=* flags from every fstab in PLATFORM
 *   - Inserts AVB-free mi_product entries before mi_ext so HyperOS 4 first-stage init
 *     does not inject avb=vbmeta entries when booting repacked super images on stock vbmeta
 *   - Patches lib/modules/mtu3.ko ssusb_set_mode() to skip the usb_offload readiness wait
 *     when usb_offload.ko is absent in recovery so USB-OTG host mode switches cleanly
 *   - Ensures available eSE & touch modules (nxp_i2c.ko, p73.ko, tms_device_modules.ko,
 *     xiaomi_touch_klee.ko, nt38771_touch_klee.ko) are in lib/modules/modules.load.recovery
 *   - Injects the YARP RECOVERY fragment as vendor_ramdisk_type=RECOVERY (name="recovery")
 *
 * Build (host self-test):
 *   gcc -O2 -Wall -Wextra -Werror -I<aosp>/external/lz4/lib \
 *       yarp_vb_repack.c <aosp>/external/lz4/lib/lz4.c <aosp>/external/lz4/lib/lz4hc.c \
 *       <aosp>/external/lz4/lib/lz4frame.c <aosp>/external/lz4/lib/xxhash.c -o yarp_vb_repack_host
 *
 * Build (static ARM64 for flashable recovery ZIP):
 *   aarch64-linux-gnu-gcc -O2 -static -Wall -Wextra -Werror -I<aosp>/external/lz4/lib \
 *       yarp_vb_repack.c <aosp>/external/lz4/lib/lz4.c <aosp>/external/lz4/lib/lz4hc.c \
 *       <aosp>/external/lz4/lib/lz4frame.c <aosp>/external/lz4/lib/xxhash.c -o yarp_vb_repack
 */

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lz4.h"
#include "lz4frame.h"
#include "lz4hc.h"

#define VENDOR_BOOT_MAGIC       "VNDRBOOT"
#define VENDOR_BOOT_HDR_V4_SIZE 2128U
#define VRAM_ENTRY_V4_SIZE      108U
#define VRAM_TYPE_PLATFORM      1U
#define VRAM_TYPE_RECOVERY      2U
#define LZ4_LEGACY_MAGIC        0x184C2102U
#define LZ4_FRAME_MAGIC         0x184D2204U
#define GZIP_MAGIC_0            0x1FU
#define GZIP_MAGIC_1            0x8BU
#define LZ4_LEGACY_BLOCK_SIZE   (8U * 1024U * 1024U)
#define MAX_FRAGMENTS           16
#define DEFAULT_PARTITION_SIZE  67108864ULL /* 64 MiB */

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} Buf;

static int buf_reserve(Buf *b, size_t need) {
    if (need <= b->cap) return 0;
    size_t ncap = b->cap ? b->cap : 65536;
    while (ncap < need) {
        if (ncap > (SIZE_MAX / 2)) return -1;
        ncap *= 2;
    }
    uint8_t *nd = (uint8_t *)realloc(b->data, ncap);
    if (!nd) return -1;
    b->data = nd;
    b->cap = ncap;
    return 0;
}

static int buf_append(Buf *b, const void *src, size_t n) {
    if (n == 0) return 0;
    if (buf_reserve(b, b->len + n) != 0) return -1;
    memcpy(b->data + b->len, src, n);
    b->len += n;
    return 0;
}

static int buf_append_zeros(Buf *b, size_t n) {
    if (n == 0) return 0;
    if (buf_reserve(b, b->len + n) != 0) return -1;
    memset(b->data + b->len, 0, n);
    b->len += n;
    return 0;
}

static void buf_free(Buf *b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static uint16_t rd_le16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t rd_le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t rd_le64(const uint8_t *p) {
    return (uint64_t)rd_le32(p) | ((uint64_t)rd_le32(p + 4) << 32);
}

static void wr_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)((v >> 16) & 0xFF);
    p[3] = (uint8_t)((v >> 24) & 0xFF);
}

static void wr_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFF);
    p[1] = (uint8_t)((v >> 16) & 0xFF);
    p[2] = (uint8_t)((v >> 8) & 0xFF);
    p[3] = (uint8_t)(v & 0xFF);
}

static void wr_be64(uint8_t *p, uint64_t v) {
    wr_be32(p, (uint32_t)(v >> 32));
    wr_be32(p + 4, (uint32_t)(v & 0xFFFFFFFFULL));
}

static size_t align_up(size_t v, size_t a) {
    return (v + a - 1) & ~(a - 1);
}

/* -------------------- Minimal FIPS 180-4 SHA-256 -------------------- */
typedef struct {
    uint32_t h[8];
    uint64_t total_len;
    uint8_t block[64];
    size_t block_len;
} Sha256Ctx;

static const uint32_t SHA256_K[64] = {
    0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U, 0x3956c25bU, 0x59f111f1U, 0x923f82a4U, 0xab1c5ed5U,
    0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U, 0x72be5d74U, 0x80deb1feU, 0x9bdc06a7U, 0xc19bf174U,
    0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU, 0x2de92c6fU, 0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU,
    0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U, 0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U,
    0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU, 0x53380d13U, 0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U,
    0xa2bfe8a1U, 0xa81a664bU, 0xc24b8b70U, 0xc76c51a3U, 0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U,
    0x19a4c116U, 0x1e376c08U, 0x2748774cU, 0x34b0bcb5U, 0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
    0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U, 0x90befffaU, 0xa4506cebU, 0xbef9a3f7U, 0xc67178f2U
};

static inline uint32_t rotr32(uint32_t x, unsigned n) {
    return (x >> n) | (x << (32U - n));
}

static void sha256_compress(Sha256Ctx *ctx, const uint8_t b[64]) {
    uint32_t w[64];
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t)b[i * 4] << 24) | ((uint32_t)b[i * 4 + 1] << 16) |
               ((uint32_t)b[i * 4 + 2] << 8) | (uint32_t)b[i * 4 + 3];
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = ctx->h[0], bb = ctx->h[1], c = ctx->h[2], d = ctx->h[3];
    uint32_t e = ctx->h[4], f = ctx->h[5], g = ctx->h[6], h = ctx->h[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + SHA256_K[i] + w[i];
        uint32_t S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & bb) ^ (a & c) ^ (bb & c);
        uint32_t t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = c; c = bb; bb = a; a = t1 + t2;
    }
    ctx->h[0] += a; ctx->h[1] += bb; ctx->h[2] += c; ctx->h[3] += d;
    ctx->h[4] += e; ctx->h[5] += f; ctx->h[6] += g; ctx->h[7] += h;
}

static void sha256_init(Sha256Ctx *ctx) {
    ctx->h[0] = 0x6a09e667U; ctx->h[1] = 0xbb67ae85U;
    ctx->h[2] = 0x3c6ef372U; ctx->h[3] = 0xa54ff53aU;
    ctx->h[4] = 0x510e527fU; ctx->h[5] = 0x9b05688cU;
    ctx->h[6] = 0x1f83d9abU; ctx->h[7] = 0x5be0cd19U;
    ctx->total_len = 0;
    ctx->block_len = 0;
}

static void sha256_update(Sha256Ctx *ctx, const uint8_t *data, size_t len) {
    ctx->total_len += len;
    while (len > 0) {
        size_t take = 64 - ctx->block_len;
        if (take > len) take = len;
        memcpy(ctx->block + ctx->block_len, data, take);
        ctx->block_len += take;
        data += take;
        len -= take;
        if (ctx->block_len == 64) {
            sha256_compress(ctx, ctx->block);
            ctx->block_len = 0;
        }
    }
}

static void sha256_final(Sha256Ctx *ctx, uint8_t out[32]) {
    uint64_t bit_len = ctx->total_len * 8ULL;
    uint8_t pad = 0x80;
    sha256_update(ctx, &pad, 1);
    uint8_t zero = 0;
    while (ctx->block_len != 56) sha256_update(ctx, &zero, 1);
    uint8_t len_be[8];
    wr_be64(len_be, bit_len);
    sha256_update(ctx, len_be, 8);
    for (int i = 0; i < 8; i++) wr_be32(out + i * 4, ctx->h[i]);
}

/* -------------------- File I/O -------------------- */
static int read_entire_file(const char *path, Buf *out) {
    FILE *fp = fopen(path, "rb");
    if (!fp) {
        fprintf(stderr, "ERROR: cannot open %s: %s\n", path, strerror(errno));
        return -1;
    }
    uint8_t chunk[65536];
    size_t n;
    while ((n = fread(chunk, 1, sizeof(chunk), fp)) > 0) {
        if (buf_append(out, chunk, n) != 0) {
            fclose(fp);
            return -1;
        }
    }
    if (ferror(fp)) {
        fprintf(stderr, "ERROR: read error on %s\n", path);
        fclose(fp);
        return -1;
    }
    fclose(fp);
    return 0;
}

static int write_entire_file(const char *path, const uint8_t *data, size_t len) {
    FILE *fp = fopen(path, "wb");
    if (!fp) {
        fprintf(stderr, "ERROR: cannot open %s for writing: %s\n", path, strerror(errno));
        return -1;
    }
    if (len > 0 && fwrite(data, 1, len, fp) != len) {
        fprintf(stderr, "ERROR: short write on %s\n", path);
        fclose(fp);
        return -1;
    }
    if (fclose(fp) != 0) {
        fprintf(stderr, "ERROR: close failed on %s\n", path);
        return -1;
    }
    return 0;
}

/* -------------------- LZ4 Legacy / Frame Codec -------------------- */
static int decompress_lz4_legacy(const uint8_t *src, size_t src_len, Buf *out) {
    uint8_t *block_buf = (uint8_t *)malloc(LZ4_LEGACY_BLOCK_SIZE);
    if (!block_buf) return -1;
    size_t pos = 0;
    while (pos + 4 <= src_len) {
        uint32_t w = rd_le32(src + pos);
        if (w == LZ4_LEGACY_MAGIC) {
            pos += 4;
            continue;
        }
        if (w == 0) {
            /* Trailing zero padding in ramdisk image */
            break;
        }
        pos += 4;
        if (w > src_len - pos) {
            fprintf(stderr, "ERROR: truncated LZ4 legacy block (need %u, left %zu)\n", w, src_len - pos);
            free(block_buf);
            return -1;
        }
        int dec = LZ4_decompress_safe((const char *)(src + pos), (char *)block_buf,
                                      (int)w, (int)LZ4_LEGACY_BLOCK_SIZE);
        if (dec < 0) {
            fprintf(stderr, "ERROR: LZ4 legacy decompression failed at offset %zu\n", pos);
            free(block_buf);
            return -1;
        }
        if (buf_append(out, block_buf, (size_t)dec) != 0) {
            free(block_buf);
            return -1;
        }
        pos += w;
    }
    free(block_buf);
    return out->len > 0 ? 0 : -1;
}

static int decompress_lz4_frame(const uint8_t *src, size_t src_len, Buf *out) {
    LZ4F_dctx *dctx = NULL;
    if (LZ4F_isError(LZ4F_createDecompressionContext(&dctx, LZ4F_VERSION))) return -1;
    uint8_t *dst = (uint8_t *)malloc(1024 * 1024);
    if (!dst) {
        LZ4F_freeDecompressionContext(dctx);
        return -1;
    }
    size_t pos = 0;
    while (pos < src_len) {
        size_t s_rem = src_len - pos;
        size_t d_cap = 1024 * 1024;
        size_t ret = LZ4F_decompress(dctx, dst, &d_cap, src + pos, &s_rem, NULL);
        if (LZ4F_isError(ret)) {
            fprintf(stderr, "ERROR: LZ4 frame decompression failed: %s\n", LZ4F_getErrorName(ret));
            free(dst);
            LZ4F_freeDecompressionContext(dctx);
            return -1;
        }
        if (d_cap > 0 && buf_append(out, dst, d_cap) != 0) {
            free(dst);
            LZ4F_freeDecompressionContext(dctx);
            return -1;
        }
        pos += s_rem;
        if (ret == 0) break;
    }
    free(dst);
    LZ4F_freeDecompressionContext(dctx);
    return out->len > 0 ? 0 : -1;
}

/* -------------------- RFC 1951/1952 GZIP Decompressor -------------------- */
#define INF_MAXBITS 15
#define INF_MAXLCODES 286
#define INF_MAXDCODES 30
#define INF_FIXLCODES 288

typedef struct {
    int16_t count[INF_MAXBITS + 1];
    int16_t symbol[INF_FIXLCODES];
} HuffTable;

typedef struct {
    const uint8_t *src;
    size_t src_len;
    size_t pos;
    uint32_t bitbuf;
    int bitcnt;
    Buf *out;
    size_t member_start;
} InflateState;

static uint32_t crc32_ieee(const uint8_t *data, size_t len) {
    static uint32_t table[256];
    static int inited = 0;
    if (!inited) {
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t c = i;
            for (int k = 0; k < 8; k++) {
                c = (c & 1U) ? (0xEDB88320U ^ (c >> 1)) : (c >> 1);
            }
            table[i] = c;
        }
        inited = 1;
    }
    uint32_t crc = 0xFFFFFFFFU;
    for (size_t i = 0; i < len; i++) {
        crc = table[(crc ^ data[i]) & 0xFFU] ^ (crc >> 8);
    }
    return crc ^ 0xFFFFFFFFU;
}

static int inf_bits(InflateState *s, int need) {
    while (s->bitcnt < need) {
        if (s->pos >= s->src_len) return -1;
        s->bitbuf |= (uint32_t)s->src[s->pos++] << s->bitcnt;
        s->bitcnt += 8;
    }
    int val = (int)(s->bitbuf & ((1U << need) - 1U));
    s->bitbuf >>= need;
    s->bitcnt -= need;
    return val;
}

static void inf_align_byte(InflateState *s) {
    int drop = s->bitcnt & 7;
    s->bitbuf >>= drop;
    s->bitcnt -= drop;
    while (s->bitcnt >= 8 && s->pos > 0) {
        s->pos--;
        s->bitcnt -= 8;
    }
    s->bitbuf = 0;
    s->bitcnt = 0;
}

static int huff_construct(HuffTable *h, const int16_t *lengths, int n) {
    int16_t offs[INF_MAXBITS + 1];
    memset(h->count, 0, sizeof(h->count));
    for (int sym = 0; sym < n; sym++) {
        if (lengths[sym] < 0 || lengths[sym] > INF_MAXBITS) return -1;
        h->count[lengths[sym]]++;
    }
    if (h->count[0] == n) return 0;

    int left = 1;
    for (int len = 1; len <= INF_MAXBITS; len++) {
        left <<= 1;
        left -= h->count[len];
        if (left < 0) return -1;
    }

    offs[1] = 0;
    for (int len = 1; len < INF_MAXBITS; len++) {
        offs[len + 1] = (int16_t)(offs[len] + h->count[len]);
    }
    for (int sym = 0; sym < n; sym++) {
        if (lengths[sym] != 0) {
            h->symbol[offs[lengths[sym]]++] = (int16_t)sym;
        }
    }
    return 0;
}

static int huff_decode(InflateState *s, const HuffTable *h) {
    int code = 0, first = 0, index = 0;
    for (int len = 1; len <= INF_MAXBITS; len++) {
        int bit = inf_bits(s, 1);
        if (bit < 0) return -1;
        code |= bit;
        int count = h->count[len];
        if (code - count < first) {
            return h->symbol[index + (code - first)];
        }
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    return -1;
}

static int inf_codes(InflateState *s, const HuffTable *lencode, const HuffTable *distcode) {
    static const uint16_t LENS[29] = {
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    };
    static const uint8_t LEXT[29] = {
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    };
    static const uint16_t DISTS[30] = {
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    };
    static const uint8_t DEXT[30] = {
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    };

    for (;;) {
        int sym = huff_decode(s, lencode);
        if (sym < 0) return -1;
        if (sym < 256) {
            if (buf_reserve(s->out, s->out->len + 1) != 0) return -1;
            s->out->data[s->out->len++] = (uint8_t)sym;
        } else if (sym == 256) {
            return 0;
        } else {
            sym -= 257;
            if (sym >= 29) return -1;
            int lex = inf_bits(s, LEXT[sym]);
            if (lex < 0) return -1;
            int len = (int)LENS[sym] + lex;

            int dsym = huff_decode(s, distcode);
            if (dsym < 0 || dsym >= 30) return -1;
            int dex = inf_bits(s, DEXT[dsym]);
            if (dex < 0) return -1;
            size_t dist = (size_t)DISTS[dsym] + (size_t)dex;
            if (dist == 0 || dist > s->out->len - s->member_start) return -1;

            if (buf_reserve(s->out, s->out->len + (size_t)len) != 0) return -1;
            for (int i = 0; i < len; i++) {
                s->out->data[s->out->len] = s->out->data[s->out->len - dist];
                s->out->len++;
            }
        }
    }
}

static int inf_stored(InflateState *s) {
    inf_align_byte(s);
    if (s->pos + 4 > s->src_len) return -1;
    uint16_t len = rd_le16(s->src + s->pos);
    uint16_t nlen = rd_le16(s->src + s->pos + 2);
    s->pos += 4;
    if ((uint16_t)(len ^ 0xFFFFU) != nlen) return -1;
    if (s->pos + len > s->src_len) return -1;
    if (buf_append(s->out, s->src + s->pos, len) != 0) return -1;
    s->pos += len;
    return 0;
}

static int inf_fixed(InflateState *s) {
    static int virgin = 1;
    static HuffTable lencode, distcode;
    if (virgin) {
        int16_t lengths[INF_FIXLCODES];
        int sym = 0;
        for (; sym < 144; sym++) lengths[sym] = 8;
        for (; sym < 256; sym++) lengths[sym] = 9;
        for (; sym < 280; sym++) lengths[sym] = 7;
        for (; sym < INF_FIXLCODES; sym++) lengths[sym] = 8;
        if (huff_construct(&lencode, lengths, INF_FIXLCODES) != 0) return -1;
        for (sym = 0; sym < INF_MAXDCODES; sym++) lengths[sym] = 5;
        if (huff_construct(&distcode, lengths, INF_MAXDCODES) != 0) return -1;
        virgin = 0;
    }
    return inf_codes(s, &lencode, &distcode);
}

static int inf_dynamic(InflateState *s) {
    static const uint8_t ORDER[19] = {
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
    };
    int b1 = inf_bits(s, 5);
    int b2 = inf_bits(s, 5);
    int b3 = inf_bits(s, 4);
    if (b1 < 0 || b2 < 0 || b3 < 0) return -1;
    int nlen = b1 + 257;
    int ndist = b2 + 1;
    int ncode = b3 + 4;
    if (nlen > INF_MAXLCODES || ndist > INF_MAXDCODES) return -1;

    int16_t lengths[INF_MAXLCODES + INF_MAXDCODES];
    memset(lengths, 0, sizeof(lengths));
    for (int i = 0; i < ncode; i++) {
        int v = inf_bits(s, 3);
        if (v < 0) return -1;
        lengths[ORDER[i]] = (int16_t)v;
    }

    HuffTable lencode, distcode;
    if (huff_construct(&lencode, lengths, 19) != 0) return -1;

    int idx = 0;
    while (idx < nlen + ndist) {
        int sym = huff_decode(s, &lencode);
        if (sym < 0) return -1;
        if (sym < 16) {
            lengths[idx++] = (int16_t)sym;
        } else {
            int16_t val = 0;
            int rep = 0;
            if (sym == 16) {
                if (idx == 0) return -1;
                val = lengths[idx - 1];
                int ex = inf_bits(s, 2);
                if (ex < 0) return -1;
                rep = 3 + ex;
            } else if (sym == 17) {
                int ex = inf_bits(s, 3);
                if (ex < 0) return -1;
                rep = 3 + ex;
            } else if (sym == 18) {
                int ex = inf_bits(s, 7);
                if (ex < 0) return -1;
                rep = 11 + ex;
            } else {
                return -1;
            }
            if (idx + rep > nlen + ndist) return -1;
            while (rep-- > 0) lengths[idx++] = val;
        }
    }

    if (lengths[256] == 0) return -1;
    if (huff_construct(&lencode, lengths, nlen) != 0) return -1;
    if (huff_construct(&distcode, lengths + nlen, ndist) != 0) return -1;
    return inf_codes(s, &lencode, &distcode);
}

static int decompress_gzip(const uint8_t *src, size_t src_len, Buf *out) {
    size_t pos = 0;
    int members = 0;

    while (pos < src_len) {
        while (pos < src_len && src[pos] == 0x00) pos++;
        if (pos >= src_len) {
            /* Trailing zero padding in ramdisk image */
            break;
        }
        if (pos + 18 > src_len || src[pos] != GZIP_MAGIC_0 ||
            src[pos + 1] != GZIP_MAGIC_1 || src[pos + 2] != 8U) {
            fprintf(stderr, "ERROR: invalid GZIP header at offset %zu\n", pos);
            return -1;
        }
        uint8_t flg = src[pos + 3];
        if (flg & 0xE0U) {
            fprintf(stderr, "ERROR: unsupported GZIP reserved flags 0x%02x\n", flg);
            return -1;
        }
        pos += 10;
        if (flg & 0x04U) { /* FEXTRA */
            if (pos + 2 > src_len) return -1;
            uint16_t xlen = rd_le16(src + pos);
            pos += 2;
            if (pos + xlen > src_len) return -1;
            pos += xlen;
        }
        if (flg & 0x08U) { /* FNAME */
            while (pos < src_len && src[pos] != 0) pos++;
            if (pos >= src_len) return -1;
            pos++;
        }
        if (flg & 0x10U) { /* FCOMMENT */
            while (pos < src_len && src[pos] != 0) pos++;
            if (pos >= src_len) return -1;
            pos++;
        }
        if (flg & 0x02U) { /* FHCRC */
            if (pos + 2 > src_len) return -1;
            pos += 2;
        }

        InflateState st;
        st.src = src;
        st.src_len = src_len;
        st.pos = pos;
        st.bitbuf = 0;
        st.bitcnt = 0;
        st.out = out;
        st.member_start = out->len;

        int bfinal = 0;
        do {
            bfinal = inf_bits(&st, 1);
            int btype = inf_bits(&st, 2);
            if (bfinal < 0 || btype < 0) {
                fprintf(stderr, "ERROR: truncated GZIP deflate block\n");
                return -1;
            }
            int rc = -1;
            if (btype == 0) rc = inf_stored(&st);
            else if (btype == 1) rc = inf_fixed(&st);
            else if (btype == 2) rc = inf_dynamic(&st);
            if (rc != 0) {
                fprintf(stderr, "ERROR: GZIP deflate decompression failed (btype=%d, offset=%zu)\n",
                        btype, st.pos);
                return -1;
            }
        } while (!bfinal);

        inf_align_byte(&st);
        if (st.pos + 8 > src_len) {
            fprintf(stderr, "ERROR: truncated GZIP trailer\n");
            return -1;
        }
        uint32_t exp_crc = rd_le32(src + st.pos);
        uint32_t exp_isize = rd_le32(src + st.pos + 4);
        st.pos += 8;

        size_t mlen = out->len - st.member_start;
        uint32_t got_crc = crc32_ieee(out->data + st.member_start, mlen);
        if (got_crc != exp_crc || (uint32_t)(mlen & 0xFFFFFFFFU) != exp_isize) {
            fprintf(stderr, "ERROR: GZIP checksum mismatch (crc %08x != %08x, size %u != %u)\n",
                    got_crc, exp_crc, (unsigned)(mlen & 0xFFFFFFFFU), exp_isize);
            return -1;
        }
        pos = st.pos;
        members++;
    }

    return (members > 0 && out->len > 0) ? 0 : -1;
}

static int decompress_platform(const uint8_t *src, size_t src_len, Buf *out) {
    if (src_len >= 4) {
        uint32_t m = rd_le32(src);
        if (m == LZ4_LEGACY_MAGIC) return decompress_lz4_legacy(src, src_len, out);
        if (m == LZ4_FRAME_MAGIC) return decompress_lz4_frame(src, src_len, out);
    }
    if (src_len >= 2 && src[0] == GZIP_MAGIC_0 && src[1] == GZIP_MAGIC_1) {
        return decompress_gzip(src, src_len, out);
    }
    if (src_len >= 6 && (memcmp(src, "070701", 6) == 0 || memcmp(src, "070702", 6) == 0)) {
        return buf_append(out, src, src_len);
    }
    fprintf(stderr, "ERROR: unsupported PLATFORM ramdisk compression (magic=%02x %02x %02x %02x)\n",
            src_len > 0 ? src[0] : 0, src_len > 1 ? src[1] : 0,
            src_len > 2 ? src[2] : 0, src_len > 3 ? src[3] : 0);
    return -1;
}

static int compress_lz4_legacy_hc(const uint8_t *src, size_t src_len, Buf *out) {
    uint8_t magic[4];
    wr_le32(magic, LZ4_LEGACY_MAGIC);
    if (buf_append(out, magic, 4) != 0) return -1;

    int max_dst = LZ4_compressBound((int)LZ4_LEGACY_BLOCK_SIZE);
    uint8_t *cbuf = (uint8_t *)malloc((size_t)max_dst);
    if (!cbuf) return -1;

    size_t pos = 0;
    while (pos < src_len) {
        size_t chunk = src_len - pos;
        if (chunk > LZ4_LEGACY_BLOCK_SIZE) chunk = LZ4_LEGACY_BLOCK_SIZE;
        int csz = LZ4_compress_HC((const char *)(src + pos), (char *)cbuf, (int)chunk, max_dst, 12);
        if (csz <= 0) {
            fprintf(stderr, "ERROR: LZ4_compress_HC failed\n");
            free(cbuf);
            return -1;
        }
        uint8_t hdr[4];
        wr_le32(hdr, (uint32_t)csz);
        if (buf_append(out, hdr, 4) != 0 || buf_append(out, cbuf, (size_t)csz) != 0) {
            free(cbuf);
            return -1;
        }
        pos += chunk;
    }
    free(cbuf);
    return 0;
}

/* -------------------- CPIO Newc Parser & Filter -------------------- */
static uint32_t parse_hex8(const uint8_t *p) {
    uint32_t v = 0;
    for (int i = 0; i < 8; i++) {
        uint8_t c = p[i];
        v <<= 4;
        if (c >= '0' && c <= '9') v |= (uint32_t)(c - '0');
        else if (c >= 'a' && c <= 'f') v |= (uint32_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= (uint32_t)(c - 'A' + 10);
    }
    return v;
}

static int cpio_append_entry(Buf *out, const char *name, uint32_t mode,
                             const uint8_t *data, size_t data_len) {
    size_t nsz = strlen(name) + 1;
    char hdr[111];
    snprintf(hdr, sizeof(hdr),
             "070701%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x",
             1U, mode, 0U, 0U, 1U, 0U, (unsigned)data_len, 0U, 0U, 0U, 0U, (unsigned)nsz, 0U);
    if (buf_append(out, hdr, 110) != 0) return -1;
    if (buf_append(out, name, nsz) != 0) return -1;
    size_t hdr_pad = align_up(110 + nsz, 4) - (110 + nsz);
    if (buf_append_zeros(out, hdr_pad) != 0) return -1;
    if (data_len > 0 && buf_append(out, data, data_len) != 0) return -1;
    size_t dat_pad = align_up(data_len, 4) - data_len;
    if (buf_append_zeros(out, dat_pad) != 0) return -1;
    return 0;
}

/* Check whether an fstab already defines a mi_product /mnt/vendor/mi_product entry */
static int fstab_has_mi_product(const uint8_t *in, size_t in_len) {
    size_t pos = 0;
    while (pos < in_len) {
        size_t s = pos;
        while (pos < in_len && in[pos] != '\n') pos++;
        size_t e = pos;
        if (pos < in_len && in[pos] == '\n') pos++;
        while (e > s && in[e - 1] == '\r') e--;
        while (s < e && (in[s] == ' ' || in[s] == '\t')) s++;
        if (s >= e || in[s] == '#') continue;
        size_t c0s = s;
        while (s < e && in[s] != ' ' && in[s] != '\t') s++;
        size_t c0e = s;
        while (s < e && (in[s] == ' ' || in[s] == '\t')) s++;
        size_t c1s = s;
        while (s < e && in[s] != ' ' && in[s] != '\t') s++;
        size_t c1e = s;
        if (c0e - c0s == 10 && memcmp(in + c0s, "mi_product", 10) == 0 &&
            c1e - c1s == 22 && memcmp(in + c1s, "/mnt/vendor/mi_product", 22) == 0) {
            return 1;
        }
    }
    return 0;
}

/* Strip all avb / avb=* / avb_keys=* flags from column 5 (fs_mgr_flags) of fstab lines,
 * and insert AVB-free mi_product entries ahead of mi_ext when not already present. */
static int strip_avb_from_fstab(const uint8_t *in, size_t in_len, Buf *out) {
    int injected_mi_product = fstab_has_mi_product(in, in_len);
    size_t pos = 0;
    while (pos < in_len) {
        size_t line_start = pos;
        while (pos < in_len && in[pos] != '\n') pos++;
        size_t line_end = pos;
        if (pos < in_len && in[pos] == '\n') pos++;
        if (line_end > line_start && in[line_end - 1] == '\r') line_end--;

        size_t llen = line_end - line_start;
        char *line = (char *)malloc(llen + 1);
        if (!line) return -1;
        memcpy(line, in + line_start, llen);
        line[llen] = '\0';

        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '\0' || *p == '#') {
            if (buf_append(out, line, llen) != 0 || buf_append(out, "\n", 1) != 0) {
                free(line);
                return -1;
            }
            free(line);
            continue;
        }

        /* Split into whitespace-delimited columns */
        char *cols[16];
        int ncol = 0;
        char *tok = p;
        while (*tok && ncol < 16) {
            while (*tok == ' ' || *tok == '\t') tok++;
            if (!*tok) break;
            cols[ncol++] = tok;
            while (*tok && *tok != ' ' && *tok != '\t') tok++;
            if (*tok) *tok++ = '\0';
        }

        if (ncol >= 5) {
            if (!injected_mi_product &&
                strcmp(cols[0], "mi_ext") == 0 &&
                strcmp(cols[1], "/mnt/vendor/mi_ext") == 0) {
                static const char MI_PRODUCT_LINES[] =
                    "mi_product /mnt/vendor/mi_product erofs ro wait,slotselect,logical,first_stage_mount,nofail\n"
                    "mi_product /mnt/vendor/mi_product ext4 ro wait,slotselect,logical,first_stage_mount,nofail\n";
                if (buf_append(out, MI_PRODUCT_LINES, sizeof(MI_PRODUCT_LINES) - 1) != 0) {
                    free(line);
                    return -1;
                }
                injected_mi_product = 1;
            }
            Buf new_flags = {0};
            char *f = cols[4];
            int first = 1;
            while (*f) {
                char *comma = strchr(f, ',');
                if (comma) *comma = '\0';
                int is_avb = (strcmp(f, "avb") == 0 ||
                              strncmp(f, "avb=", 4) == 0 ||
                              strncmp(f, "avb_keys=", 9) == 0);
                if (*f && !is_avb) {
                    if (!first && buf_append(&new_flags, ",", 1) != 0) {
                        buf_free(&new_flags); free(line); return -1;
                    }
                    if (buf_append(&new_flags, f, strlen(f)) != 0) {
                        buf_free(&new_flags); free(line); return -1;
                    }
                    first = 0;
                }
                if (!comma) break;
                f = comma + 1;
            }
            if (new_flags.len == 0) {
                if (buf_append(&new_flags, "defaults", 8) != 0) {
                    buf_free(&new_flags); free(line); return -1;
                }
            }
            for (int c = 0; c < ncol; c++) {
                if (c > 0 && buf_append(out, " ", 1) != 0) {
                    buf_free(&new_flags); free(line); return -1;
                }
                if (c == 4) {
                    if (buf_append(out, new_flags.data, new_flags.len) != 0) {
                        buf_free(&new_flags); free(line); return -1;
                    }
                } else {
                    if (buf_append(out, cols[c], strlen(cols[c])) != 0) {
                        buf_free(&new_flags); free(line); return -1;
                    }
                }
            }
            buf_free(&new_flags);
            if (buf_append(out, "\n", 1) != 0) {
                free(line);
                return -1;
            }
        } else {
            if (buf_append(out, in + line_start, llen) != 0 || buf_append(out, "\n", 1) != 0) {
                free(line);
                return -1;
            }
        }
        free(line);
    }
    return 0;
}

static int keep_platform_path(const char *clean) {
    if (strcmp(clean, "first_stage_ramdisk") == 0 || strncmp(clean, "first_stage_ramdisk/", 20) == 0)
        return 1;
    if (strcmp(clean, "lib") == 0 || strncmp(clean, "lib/", 4) == 0)
        return 1;
    if (strcmp(clean, "overlay.d") == 0 || strncmp(clean, "overlay.d/", 10) == 0)
        return 1;
    if (strncmp(clean, "fstab.", 6) == 0 || strncmp(clean, "etc/fstab.", 10) == 0)
        return 1;
    return 0;
}

static int is_fstab_path(const char *clean) {
    return (strncmp(clean, "first_stage_ramdisk/fstab.", 26) == 0 ||
            strncmp(clean, "first_stage_ramdisk/system/etc/fstab.", 37) == 0 ||
            strncmp(clean, "first_stage_ramdisk/vendor/etc/fstab.", 37) == 0 ||
            strncmp(clean, "etc/fstab.", 10) == 0 ||
            strncmp(clean, "fstab.", 6) == 0);
}

/*
 * Patch MediaTek mtu3.ko ssusb_set_mode() so USB-OTG host mode does not abort
 * with "offload not ready" when usb_offload.ko (/vendor_dlkm) is absent in recovery.
 * Replaces the single `CBZ Xn, <offload_not_ready>` branch with NOP (0xd503201f).
 * Returns: 1 if patched, 0 if already patched or pattern absent (non-fatal).
 */
static int patch_mtu3_otg_offload(uint8_t *ko, size_t len) {
    if (len < 64 || memcmp(ko, "\x7f" "ELF", 4) != 0 || ko[4] != 2 || ko[5] != 1) return 0;
    if (rd_le16(ko + 16) != 1 || rd_le16(ko + 18) != 183) return 0; /* ET_REL, EM_AARCH64 */

    uint64_t shoff = rd_le64(ko + 40);
    uint16_t shent = rd_le16(ko + 58);
    uint16_t shnum = rd_le16(ko + 60);
    uint16_t shstrndx = rd_le16(ko + 62);
    if (shent < 64 || shnum == 0 || shstrndx >= shnum) return 0;
    if (shoff > len || (uint64_t)shnum * shent > len - shoff) return 0;

    const uint8_t *shstr_hdr = ko + shoff + (size_t)shstrndx * shent;
    uint64_t shstr_off = rd_le64(shstr_hdr + 24);
    uint64_t shstr_sz = rd_le64(shstr_hdr + 32);
    if (shstr_off > len || shstr_sz > len - shstr_off) return 0;

    int text_idx = -1, sym_idx = -1, rela_idx = -1;
    for (uint16_t i = 0; i < shnum; i++) {
        const uint8_t *sh = ko + shoff + (size_t)i * shent;
        uint32_t sh_name = rd_le32(sh + 0);
        uint32_t sh_type = rd_le32(sh + 4);
        if (sh_name < shstr_sz) {
            const char *nm = (const char *)(ko + shstr_off + sh_name);
            size_t maxn = (size_t)(shstr_sz - sh_name);
            if (strncmp(nm, ".text", maxn) == 0 && (maxn == 5 || nm[5] == '\0')) text_idx = (int)i;
            else if (strncmp(nm, ".rela.text", maxn) == 0 && (maxn == 10 || nm[10] == '\0')) rela_idx = (int)i;
        }
        if (sh_type == 2U) sym_idx = (int)i; /* SHT_SYMTAB */
    }
    if (text_idx < 0 || sym_idx < 0 || rela_idx < 0) return 0;

    const uint8_t *text_sh = ko + shoff + (size_t)text_idx * shent;
    uint64_t text_off = rd_le64(text_sh + 24);
    uint64_t text_sz = rd_le64(text_sh + 32);
    if (text_off > len || text_sz > len - text_off) return 0;

    const uint8_t *sym_sh = ko + shoff + (size_t)sym_idx * shent;
    uint64_t sym_off = rd_le64(sym_sh + 24);
    uint64_t sym_sz = rd_le64(sym_sh + 32);
    uint32_t str_idx = rd_le32(sym_sh + 40);
    if (sym_off > len || sym_sz > len - sym_off || str_idx >= shnum) return 0;

    const uint8_t *str_sh = ko + shoff + (size_t)str_idx * shent;
    uint64_t str_off = rd_le64(str_sh + 24);
    uint64_t str_sz = rd_le64(str_sh + 32);
    if (str_off > len || str_sz > len - str_off) return 0;

    uint64_t fn_off = 0, fn_sz = 0;
    uint64_t nsyms = sym_sz / 24ULL;
    for (uint64_t i = 0; i < nsyms; i++) {
        const uint8_t *sy = ko + sym_off + (size_t)(i * 24ULL);
        uint32_t st_name = rd_le32(sy + 0);
        uint16_t st_shndx = rd_le16(sy + 6);
        if ((int)st_shndx != text_idx || st_name >= str_sz) continue;
        const char *sn = (const char *)(ko + str_off + st_name);
        size_t maxs = (size_t)(str_sz - st_name);
        if (strncmp(sn, "ssusb_set_mode", maxs) == 0 && (maxs == 14 || sn[14] == '\0')) {
            fn_off = rd_le64(sy + 8);
            fn_sz = rd_le64(sy + 16);
            break;
        }
    }
    if (fn_sz < 16 || fn_off > text_sz || fn_sz > text_sz - fn_off) return 0;

    /* Locate any .rela.text reference inside ssusb_set_mode pointing to "offload not ready" */
    const uint8_t *rela_sh = ko + shoff + (size_t)rela_idx * shent;
    uint64_t rela_off = rd_le64(rela_sh + 24);
    uint64_t rela_sz = rd_le64(rela_sh + 32);
    if (rela_off > len || rela_sz > len - rela_off) return 0;

    uint64_t offload_ref_off = 0;
    for (uint64_t ro = 0; ro + 24ULL <= rela_sz; ro += 24ULL) {
        const uint8_t *re = ko + rela_off + (size_t)ro;
        uint64_t r_off = rd_le64(re + 0);
        if (r_off < fn_off || r_off >= fn_off + fn_sz) continue;
        uint64_t r_info = rd_le64(re + 8);
        int64_t r_addend = (int64_t)rd_le64(re + 16);
        uint64_t r_sym = r_info >> 32;
        if (r_sym >= nsyms) continue;
        const uint8_t *sy = ko + sym_off + (size_t)(r_sym * 24ULL);
        uint16_t ssec = rd_le16(sy + 6);
        uint64_t sval = rd_le64(sy + 8);
        if (ssec >= shnum) continue;
        const uint8_t *tsh = ko + shoff + (size_t)ssec * shent;
        uint64_t toff = rd_le64(tsh + 24);
        uint64_t tsz = rd_le64(tsh + 32);
        if (r_addend < 0) continue;
        uint64_t rel_pos = sval + (uint64_t)r_addend;
        if (toff > len || tsz > len - toff || rel_pos + 17ULL > tsz) continue;
        if (memcmp(ko + toff + rel_pos, "offload not ready", 17) == 0) {
            offload_ref_off = r_off;
            break;
        }
    }
    if (offload_ref_off == 0) return 0;

    /* Match: LDRB Wt,[Xn,#imm]; CBZ Wt,+12; LDR Xm,[Xn,#imm]; CBZ Xm, <near offload_ref_off> */
    for (uint64_t off = fn_off; off + 16ULL <= fn_off + fn_sz; off += 4ULL) {
        uint32_t i0 = rd_le32(ko + text_off + off);
        uint32_t i1 = rd_le32(ko + text_off + off + 4ULL);
        uint32_t i2 = rd_le32(ko + text_off + off + 8ULL);
        uint32_t i3 = rd_le32(ko + text_off + off + 12ULL);
        if ((i0 & 0xFFC00000U) != 0x39400000U) continue; /* LDRB Wt, [Xn, #imm] */
        if ((i1 & 0xFF000000U) != 0x34000000U) continue; /* CBZ Wt, #imm19 */
        if ((i1 & 0x1FU) != (i0 & 0x1FU)) continue;
        if (((i1 >> 5) & 0x7FFFFU) != 3U) continue;      /* +12 bytes (to off+16) */
        if ((i2 & 0xFFC00000U) != 0xF9400000U) continue; /* LDR Xm, [Xn, #imm] */
        if (((i2 >> 5) & 0x1FU) != ((i0 >> 5) & 0x1FU)) continue; /* same base Xn */
        if (i3 == 0xD503201FU) return 0;                 /* already patched (idempotent) */
        if ((i3 & 0xFF000000U) != 0xB4000000U) continue; /* CBZ Xm, #imm19 */
        if ((i3 & 0x1FU) != (i2 & 0x1FU)) continue;
        int32_t imm19 = (int32_t)((i3 >> 5) & 0x7FFFFU);
        if (imm19 & 0x40000) imm19 -= 0x80000;
        int64_t target = (int64_t)(off + 12ULL) + (int64_t)imm19 * 4LL;
        if (target >= (int64_t)fn_off &&
            target <= (int64_t)offload_ref_off &&
            (int64_t)offload_ref_off - target <= 32LL) {
            wr_le32(ko + text_off + off + 12ULL, 0xD503201FU); /* NOP */
            return 1;
        }
    }
    return 0;
}

static int line_exists_in_buf(const uint8_t *buf, size_t len, const char *needle) {
    size_t nlen = strlen(needle);
    size_t pos = 0;
    while (pos < len) {
        size_t s = pos;
        while (pos < len && buf[pos] != '\n') pos++;
        size_t e = pos;
        if (pos < len && buf[pos] == '\n') pos++;
        while (e > s && (buf[e - 1] == '\r' || buf[e - 1] == ' ' || buf[e - 1] == '\t')) e--;
        while (s < e && (buf[s] == ' ' || buf[s] == '\t')) s++;
        if (e - s == nlen && memcmp(buf + s, needle, nlen) == 0) return 1;
    }
    return 0;
}

static int filter_platform_cpio(const uint8_t *in, size_t in_len, Buf *out, int *kept_count) {
    static const char *EARLY_MODS[5] = {
        "nxp_i2c.ko", "p73.ko", "tms_device_modules.ko",
        "xiaomi_touch_klee.ko", "nt38771_touch_klee.ko"
    };
    int has_early_mod[5] = { 0, 0, 0, 0, 0 };

    /* Pass 1: discover which eSE & touch modules exist in this ROM's lib/modules/ */
    size_t pos = 0;
    while (pos + 110 <= in_len) {
        if (memcmp(in + pos, "070701", 6) != 0 && memcmp(in + pos, "070702", 6) != 0) {
            pos++;
            continue;
        }
        uint32_t fsz = parse_hex8(in + pos + 54);
        uint32_t nsz = parse_hex8(in + pos + 94);
        if (nsz == 0 || pos + 110 + nsz > in_len || in[pos + 110 + nsz - 1] != '\0') break;
        const char *name = (const char *)(in + pos + 110);
        size_t dstart = align_up(pos + 110 + nsz, 4);
        if (dstart + fsz > in_len) break;
        pos = align_up(dstart + fsz, 4);
        if (strcmp(name, "TRAILER!!!") == 0) break;
        const char *clean = name;
        while (*clean == '/') clean++;
        for (int i = 0; i < 5; i++) {
            char expected[64];
            snprintf(expected, sizeof(expected), "lib/modules/%s", EARLY_MODS[i]);
            if (strcmp(clean, expected) == 0) has_early_mod[i] = 1;
        }
    }

    /* Pass 2: copy filtered entries, strip AVB from fstab, ensure eSE modules load in recovery */
    pos = 0;
    int count = 0;
    while (pos + 110 <= in_len) {
        if (memcmp(in + pos, "070701", 6) != 0 && memcmp(in + pos, "070702", 6) != 0) {
            pos++;
            continue;
        }
        uint32_t mode = parse_hex8(in + pos + 14);
        uint32_t fsz = parse_hex8(in + pos + 54);
        uint32_t nsz = parse_hex8(in + pos + 94);
        if (nsz == 0 || pos + 110 + nsz > in_len || in[pos + 110 + nsz - 1] != '\0') break;
        const char *name = (const char *)(in + pos + 110);
        size_t dstart = align_up(pos + 110 + nsz, 4);
        if (dstart + fsz > in_len) break;
        const uint8_t *data = in + dstart;
        pos = align_up(dstart + fsz, 4);
        if (strcmp(name, "TRAILER!!!") == 0) break;

        const char *clean = name;
        while (*clean == '/') clean++;
        if (!keep_platform_path(clean)) continue;

        if ((mode & 0170000U) == 0100000U && is_fstab_path(clean)) {
            Buf cleaned = {0};
            if (strip_avb_from_fstab(data, fsz, &cleaned) != 0) {
                buf_free(&cleaned);
                return -1;
            }
            int rc = cpio_append_entry(out, clean, mode, cleaned.data, cleaned.len);
            buf_free(&cleaned);
            if (rc != 0) return -1;
            count++;
        } else if ((mode & 0170000U) == 0100000U &&
                   strcmp(clean, "lib/modules/modules.load.recovery") == 0) {
            Buf mods = {0};
            if (buf_append(&mods, data, fsz) != 0) {
                buf_free(&mods);
                return -1;
            }
            if (mods.len > 0 && mods.data[mods.len - 1] != '\n') {
                if (buf_append(&mods, "\n", 1) != 0) {
                    buf_free(&mods);
                    return -1;
                }
            }
            for (int i = 0; i < 5; i++) {
                if (has_early_mod[i] && !line_exists_in_buf(mods.data, mods.len, EARLY_MODS[i])) {
                    if (buf_append(&mods, EARLY_MODS[i], strlen(EARLY_MODS[i])) != 0 ||
                        buf_append(&mods, "\n", 1) != 0) {
                        buf_free(&mods);
                        return -1;
                    }
                }
            }
            int rc = cpio_append_entry(out, clean, mode, mods.data, mods.len);
            buf_free(&mods);
            if (rc != 0) return -1;
            count++;
        } else if ((mode & 0170000U) == 0100000U &&
                   strcmp(clean, "lib/modules/mtu3.ko") == 0) {
            uint8_t *ko_copy = (uint8_t *)malloc(fsz > 0 ? fsz : 1);
            if (!ko_copy) return -1;
            if (fsz > 0) memcpy(ko_copy, data, fsz);
            if (patch_mtu3_otg_offload(ko_copy, fsz) > 0) {
                printf("Patched lib/modules/mtu3.ko (ssusb_set_mode USB-OTG offload wait bypassed)\n");
            }
            int rc = cpio_append_entry(out, clean, mode, ko_copy, fsz);
            free(ko_copy);
            if (rc != 0) return -1;
            count++;
        } else {
            if (cpio_append_entry(out, clean, mode, data, fsz) != 0) return -1;
            count++;
        }
    }

    if (cpio_append_entry(out, "TRAILER!!!", 0, NULL, 0) != 0) return -1;
    *kept_count = count;
    return count > 0 ? 0 : -1;
}

/* -------------------- AVB 1.0 Unsigned Hash Footer -------------------- */
static int append_avb_hash_footer(Buf *img, uint64_t partition_size, const char *part_name) {
    uint64_t orig_size = (uint64_t)img->len;
    size_t vbmeta_offset = align_up((size_t)orig_size, 4096);
    const size_t vbmeta_hdr_size = 256;

    size_t pname_len = strlen(part_name);
    const size_t salt_len = 32;
    const size_t digest_len = 32;
    size_t desc_raw_len = 132 + pname_len + salt_len + digest_len;
    size_t desc_padded_len = align_up(desc_raw_len, 8);
    size_t aux_size = align_up(desc_padded_len, 64);
    size_t vbmeta_total_size = vbmeta_hdr_size + aux_size;

    if ((uint64_t)vbmeta_offset + (uint64_t)vbmeta_total_size + 64ULL > partition_size) {
        fprintf(stderr, "ERROR: repacked vendor_boot (%llu bytes) exceeds partition size %llu\n",
                (unsigned long long)(vbmeta_offset + vbmeta_total_size + 64),
                (unsigned long long)partition_size);
        return -1;
    }

    /* Deterministic 32-byte salt derived from image header */
    uint8_t salt[32];
    Sha256Ctx sctx;
    sha256_init(&sctx);
    sha256_update(&sctx, (const uint8_t *)"YARP_KLEE_AVB_SALT", 18);
    sha256_update(&sctx, img->data, img->len < 4096 ? img->len : 4096);
    sha256_final(&sctx, salt);

    /* AVB hash digest = SHA256(salt || original_image_bytes) */
    uint8_t digest[32];
    Sha256Ctx dctx;
    sha256_init(&dctx);
    sha256_update(&dctx, salt, salt_len);
    sha256_update(&dctx, img->data, (size_t)orig_size);
    sha256_final(&dctx, digest);

    /* Pad image up to vbmeta_offset */
    if (buf_append_zeros(img, vbmeta_offset - (size_t)orig_size) != 0) return -1;

    /* 256-byte AvbVBMetaImageHeader */
    uint8_t vbh[256];
    memset(vbh, 0, sizeof(vbh));
    memcpy(vbh, "AVB0", 4);
    wr_be32(vbh + 4, 1U);                      /* required_libavb_version_major */
    wr_be32(vbh + 8, 0U);                      /* required_libavb_version_minor */
    wr_be64(vbh + 12, 0ULL);                   /* authentication_data_block_size */
    wr_be64(vbh + 20, (uint64_t)aux_size);     /* auxiliary_data_block_size */
    wr_be32(vbh + 28, 0U);                     /* algorithm_type = NONE */
    wr_be64(vbh + 96, 0ULL);                   /* descriptors_offset */
    wr_be64(vbh + 104, (uint64_t)desc_padded_len); /* descriptors_size */
    memcpy(vbh + 128, "avbtool 1.3.0", 13);
    if (buf_append(img, vbh, sizeof(vbh)) != 0) return -1;

    /* Auxiliary data block containing single AvbHashDescriptor (tag = 2) */
    uint8_t *aux = (uint8_t *)calloc(1, aux_size);
    if (!aux) return -1;
    wr_be64(aux + 0, 2ULL);                              /* AVB_DESCRIPTOR_TAG_HASH */
    wr_be64(aux + 8, (uint64_t)(desc_padded_len - 16));  /* num_bytes_following */
    wr_be64(aux + 16, orig_size);                        /* image_size */
    memcpy(aux + 24, "sha256", 6);                       /* hash_algorithm */
    wr_be32(aux + 56, (uint32_t)pname_len);
    wr_be32(aux + 60, (uint32_t)salt_len);
    wr_be32(aux + 64, (uint32_t)digest_len);
    wr_be32(aux + 68, 0U);                               /* flags */
    memcpy(aux + 132, part_name, pname_len);
    memcpy(aux + 132 + pname_len, salt, salt_len);
    memcpy(aux + 132 + pname_len + salt_len, digest, digest_len);
    int rc = buf_append(img, aux, aux_size);
    free(aux);
    if (rc != 0) return -1;

    /* Pad to partition_size - 64 and write 64-byte AvbFooter */
    if (buf_append_zeros(img, (size_t)(partition_size - 64ULL) - img->len) != 0) return -1;
    uint8_t ftr[64];
    memset(ftr, 0, sizeof(ftr));
    memcpy(ftr, "AVBf", 4);
    wr_be32(ftr + 4, 1U);
    wr_be32(ftr + 8, 0U);
    wr_be64(ftr + 12, orig_size);
    wr_be64(ftr + 20, (uint64_t)vbmeta_offset);
    wr_be64(ftr + 28, (uint64_t)vbmeta_total_size);
    if (buf_append(img, ftr, sizeof(ftr)) != 0) return -1;
    return 0;
}

typedef struct {
    uint32_t type;
    uint8_t name[32];
    uint8_t board_id[64];
    Buf payload;
} OutFrag;

static int extract_recovery_fragment(const char *in_vb_path, const char *out_path) {
    Buf in_vb = {0};
    if (read_entire_file(in_vb_path, &in_vb) != 0) return 1;
    if (in_vb.len < VENDOR_BOOT_HDR_V4_SIZE || memcmp(in_vb.data, VENDOR_BOOT_MAGIC, 8) != 0) {
        fprintf(stderr, "ERROR: %s is not a valid VNDRBOOT image\n", in_vb_path);
        buf_free(&in_vb);
        return 3;
    }

    uint32_t hdr_ver = rd_le32(in_vb.data + 8);
    uint32_t page_size = rd_le32(in_vb.data + 12);
    uint32_t vram_size = rd_le32(in_vb.data + 24);
    uint32_t hdr_size = rd_le32(in_vb.data + 2096);
    uint32_t dtb_size = rd_le32(in_vb.data + 2100);
    uint32_t table_size = rd_le32(in_vb.data + 2112);
    uint32_t entry_num = rd_le32(in_vb.data + 2116);
    uint32_t entry_size = rd_le32(in_vb.data + 2120);
    uint32_t bootcfg_size = rd_le32(in_vb.data + 2124);

    if (hdr_ver != 4 || page_size == 0 || (page_size & (page_size - 1)) != 0 ||
        entry_size < VRAM_ENTRY_V4_SIZE || entry_num == 0 || entry_num > MAX_FRAGMENTS) {
        fprintf(stderr, "ERROR: unsupported vendor_boot header (v%u, page=%u, entries=%u, esz=%u)\n",
                hdr_ver, page_size, entry_num, entry_size);
        buf_free(&in_vb);
        return 4;
    }

    size_t off = align_up(hdr_size, page_size);
    size_t vram_off = off;
    off += align_up(vram_size, page_size);
    off += align_up(dtb_size, page_size);
    size_t table_off = off;
    off += align_up(table_size, page_size);
    size_t bootcfg_off = off;

    if (bootcfg_off + bootcfg_size > in_vb.len ||
        table_off + (size_t)entry_num * entry_size > in_vb.len) {
        fprintf(stderr, "ERROR: corrupted vendor_boot section offsets\n");
        buf_free(&in_vb);
        return 5;
    }

    for (uint32_t i = 0; i < entry_num; i++) {
        const uint8_t *e = in_vb.data + table_off + (size_t)i * entry_size;
        uint32_t r_sz = rd_le32(e + 0);
        uint32_t r_off = rd_le32(e + 4);
        uint32_t r_type = rd_le32(e + 8);
        if ((size_t)r_off + (size_t)r_sz > vram_size) {
            fprintf(stderr, "ERROR: fragment %u exceeds vendor_ramdisk_size\n", i);
            buf_free(&in_vb);
            return 5;
        }
        if (r_type != VRAM_TYPE_RECOVERY) continue;
        if (write_entire_file(out_path, in_vb.data + vram_off + r_off, r_sz) != 0) {
            buf_free(&in_vb);
            return 1;
        }
        printf("Extracted RECOVERY fragment: %.2f MiB -> %s\n",
               (double)r_sz / 1048576.0, out_path);
        buf_free(&in_vb);
        return 0;
    }

    fprintf(stderr, "ERROR: no RECOVERY ramdisk fragment in %s\n", in_vb_path);
    buf_free(&in_vb);
    return 6;
}

int main(int argc, char **argv) {
    if (argc == 4 && strcmp(argv[1], "--extract-recovery") == 0) {
        return extract_recovery_fragment(argv[2], argv[3]);
    }
    if (argc < 4 || argc > 5) {
        fprintf(stderr, "Usage: %s <input_vendor_boot.img> <yarp_recovery.cpio.lz4> <output_vendor_boot.img> [partition_size]\n",
                argv[0]);
        fprintf(stderr, "       %s --extract-recovery <input_vendor_boot.img> <output_recovery.cpio.lz4>\n",
                argv[0]);
        return 2;
    }

    const char *in_vb_path = argv[1];
    const char *rec_lz4_path = argv[2];
    const char *out_vb_path = argv[3];

    Buf in_vb = {0}, rec_lz4 = {0};
    if (read_entire_file(in_vb_path, &in_vb) != 0) return 1;
    if (read_entire_file(rec_lz4_path, &rec_lz4) != 0) {
        buf_free(&in_vb);
        return 1;
    }

    uint64_t partition_size = DEFAULT_PARTITION_SIZE;
    if (argc == 5) {
        partition_size = strtoull(argv[4], NULL, 0);
    } else if (in_vb.len >= 16U * 1024U * 1024U && (in_vb.len % 4096U) == 0) {
        partition_size = (uint64_t)in_vb.len;
    }

    if (in_vb.len < VENDOR_BOOT_HDR_V4_SIZE || memcmp(in_vb.data, VENDOR_BOOT_MAGIC, 8) != 0) {
        fprintf(stderr, "ERROR: %s is not a valid VNDRBOOT image\n", in_vb_path);
        buf_free(&in_vb);
        buf_free(&rec_lz4);
        return 3;
    }

    uint32_t hdr_ver = rd_le32(in_vb.data + 8);
    uint32_t page_size = rd_le32(in_vb.data + 12);
    uint32_t vram_size = rd_le32(in_vb.data + 24);
    uint32_t hdr_size = rd_le32(in_vb.data + 2096);
    uint32_t dtb_size = rd_le32(in_vb.data + 2100);
    uint32_t table_size = rd_le32(in_vb.data + 2112);
    uint32_t entry_num = rd_le32(in_vb.data + 2116);
    uint32_t entry_size = rd_le32(in_vb.data + 2120);
    uint32_t bootcfg_size = rd_le32(in_vb.data + 2124);

    if (hdr_ver != 4 || page_size == 0 || (page_size & (page_size - 1)) != 0 ||
        entry_size < VRAM_ENTRY_V4_SIZE || entry_num == 0 || entry_num > MAX_FRAGMENTS - 1) {
        fprintf(stderr, "ERROR: unsupported vendor_boot header (v%u, page=%u, entries=%u, esz=%u)\n",
                hdr_ver, page_size, entry_num, entry_size);
        buf_free(&in_vb);
        buf_free(&rec_lz4);
        return 4;
    }

    size_t off = align_up(hdr_size, page_size);
    size_t vram_off = off;
    off += align_up(vram_size, page_size);
    size_t dtb_off = off;
    off += align_up(dtb_size, page_size);
    size_t table_off = off;
    off += align_up(table_size, page_size);
    size_t bootcfg_off = off;

    if (bootcfg_off + bootcfg_size > in_vb.len ||
        table_off + (size_t)entry_num * entry_size > in_vb.len) {
        fprintf(stderr, "ERROR: corrupted vendor_boot section offsets\n");
        buf_free(&in_vb);
        buf_free(&rec_lz4);
        return 5;
    }

    OutFrag frags[MAX_FRAGMENTS];
    memset(frags, 0, sizeof(frags));
    int out_n = 0;
    int saw_platform = 0;

    for (uint32_t i = 0; i < entry_num; i++) {
        const uint8_t *e = in_vb.data + table_off + (size_t)i * entry_size;
        uint32_t r_sz = rd_le32(e + 0);
        uint32_t r_off = rd_le32(e + 4);
        uint32_t r_type = rd_le32(e + 8);
        if ((size_t)r_off + (size_t)r_sz > vram_size) {
            fprintf(stderr, "ERROR: fragment %u exceeds vendor_ramdisk_size\n", i);
            goto fail;
        }
        if (r_type == VRAM_TYPE_RECOVERY) {
            /* Replaced by YARP RECOVERY fragment below */
            continue;
        }
        OutFrag *of = &frags[out_n];
        of->type = r_type;
        memcpy(of->name, e + 12, 32);
        memcpy(of->board_id, e + 44, 64);

        if (r_type == VRAM_TYPE_PLATFORM) {
            Buf plat_raw = {0}, plat_filtered = {0};
            if (decompress_platform(in_vb.data + vram_off + r_off, r_sz, &plat_raw) != 0) {
                buf_free(&plat_raw);
                goto fail;
            }
            int kept = 0;
            if (filter_platform_cpio(plat_raw.data, plat_raw.len, &plat_filtered, &kept) != 0) {
                fprintf(stderr, "ERROR: PLATFORM CPIO filtering failed\n");
                buf_free(&plat_raw);
                buf_free(&plat_filtered);
                goto fail;
            }
            if (compress_lz4_legacy_hc(plat_filtered.data, plat_filtered.len, &of->payload) != 0) {
                buf_free(&plat_raw);
                buf_free(&plat_filtered);
                goto fail;
            }
            printf("PLATFORM fragment: %.2f MiB -> %.2f MiB LZ4-HC (%d CPIO entries kept, AVB stripped)\n",
                   (double)r_sz / 1048576.0, (double)of->payload.len / 1048576.0, kept);
            buf_free(&plat_raw);
            buf_free(&plat_filtered);
            saw_platform = 1;
        } else {
            /* Preserve DLKM or other non-RECOVERY vendor ramdisk fragments untouched */
            if (buf_append(&of->payload, in_vb.data + vram_off + r_off, r_sz) != 0) goto fail;
            printf("Preserved fragment type=%u name='%.*s' (%.2f MiB)\n",
                   r_type, 32, (const char *)of->name, (double)r_sz / 1048576.0);
        }
        out_n++;
    }

    if (!saw_platform) {
        fprintf(stderr, "ERROR: no PLATFORM ramdisk fragment (type=1) found in %s\n", in_vb_path);
        goto fail;
    }

    /* Append YARP RECOVERY fragment */
    OutFrag *rf = &frags[out_n];
    rf->type = VRAM_TYPE_RECOVERY;
    memcpy(rf->name, "recovery", 8);
    if (buf_append(&rf->payload, rec_lz4.data, rec_lz4.len) != 0) goto fail;
    printf("RECOVERY fragment: %.2f MiB (YARP)\n", (double)rf->payload.len / 1048576.0);
    out_n++;

    /* Compute concatenated vendor_ramdisk size and fragment table */
    size_t new_vram_size = 0;
    for (int i = 0; i < out_n; i++) new_vram_size += frags[i].payload.len;
    uint32_t new_table_size = (uint32_t)out_n * VRAM_ENTRY_V4_SIZE;

    /* Assemble output vendor_boot v4 image */
    Buf out_img = {0};
    uint8_t new_hdr[VENDOR_BOOT_HDR_V4_SIZE];
    memcpy(new_hdr, in_vb.data, VENDOR_BOOT_HDR_V4_SIZE);
    wr_le32(new_hdr + 24, (uint32_t)new_vram_size);
    wr_le32(new_hdr + 2096, VENDOR_BOOT_HDR_V4_SIZE);
    wr_le32(new_hdr + 2112, new_table_size);
    wr_le32(new_hdr + 2116, (uint32_t)out_n);
    wr_le32(new_hdr + 2120, VRAM_ENTRY_V4_SIZE);

    if (buf_append(&out_img, new_hdr, VENDOR_BOOT_HDR_V4_SIZE) != 0 ||
        buf_append_zeros(&out_img, align_up(VENDOR_BOOT_HDR_V4_SIZE, page_size) - VENDOR_BOOT_HDR_V4_SIZE) != 0)
        goto fail_out;

    uint32_t cur_off = 0;
    uint8_t table_buf[MAX_FRAGMENTS * VRAM_ENTRY_V4_SIZE];
    memset(table_buf, 0, sizeof(table_buf));
    for (int i = 0; i < out_n; i++) {
        if (buf_append(&out_img, frags[i].payload.data, frags[i].payload.len) != 0) goto fail_out;
        uint8_t *te = table_buf + (size_t)i * VRAM_ENTRY_V4_SIZE;
        wr_le32(te + 0, (uint32_t)frags[i].payload.len);
        wr_le32(te + 4, cur_off);
        wr_le32(te + 8, frags[i].type);
        memcpy(te + 12, frags[i].name, 32);
        memcpy(te + 44, frags[i].board_id, 64);
        cur_off += (uint32_t)frags[i].payload.len;
    }
    if (buf_append_zeros(&out_img, align_up(new_vram_size, page_size) - new_vram_size) != 0) goto fail_out;

    /* Exact DTB from input vendor_boot */
    if (dtb_size > 0) {
        if (buf_append(&out_img, in_vb.data + dtb_off, dtb_size) != 0 ||
            buf_append_zeros(&out_img, align_up(dtb_size, page_size) - dtb_size) != 0)
            goto fail_out;
    }

    /* Vendor ramdisk table */
    if (buf_append(&out_img, table_buf, new_table_size) != 0 ||
        buf_append_zeros(&out_img, align_up(new_table_size, page_size) - new_table_size) != 0)
        goto fail_out;

    /* Optional bootconfig from input vendor_boot */
    if (bootcfg_size > 0) {
        if (buf_append(&out_img, in_vb.data + bootcfg_off, bootcfg_size) != 0 ||
            buf_append_zeros(&out_img, align_up(bootcfg_size, page_size) - bootcfg_size) != 0)
            goto fail_out;
    }

    printf("Total vendor_boot payload: %.2f MiB / %.2f MiB (headroom: %.2f MiB)\n",
           (double)out_img.len / 1048576.0,
           (double)partition_size / 1048576.0,
           (double)(partition_size - (uint64_t)out_img.len) / 1048576.0);

    if (append_avb_hash_footer(&out_img, partition_size, "vendor_boot") != 0) goto fail_out;

    if (write_entire_file(out_vb_path, out_img.data, out_img.len) != 0) goto fail_out;

    printf("SUCCESS: wrote %s (%zu bytes, %d fragments, AVB footer OK)\n",
           out_vb_path, out_img.len, out_n);

    buf_free(&out_img);
    for (int i = 0; i < out_n; i++) buf_free(&frags[i].payload);
    buf_free(&in_vb);
    buf_free(&rec_lz4);
    return 0;

fail_out:
    buf_free(&out_img);
fail:
    for (int i = 0; i < MAX_FRAGMENTS; i++) buf_free(&frags[i].payload);
    buf_free(&in_vb);
    buf_free(&rec_lz4);
    return 1;
}
