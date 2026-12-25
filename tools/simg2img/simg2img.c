/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Streaming Android sparse-to-raw image converter (simg2img) for YARP Recovery.
 * Supports both file inputs and stdin streaming (`-`) so large >4 GiB sparse
 * super.img files can be flashed directly from ZIP64 archives without
 * temporary extraction (`unzip -p rom.zip images/super.img | simg2img - /dev/block/by-name/super`).
 */

#define _FILE_OFFSET_BITS 64
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define SPARSE_HEADER_MAGIC 0xed26ff3au
#define SPARSE_HEADER_LEN   28u
#define CHUNK_HEADER_LEN    12u

#define CHUNK_TYPE_RAW       0xCAC1u
#define CHUNK_TYPE_FILL      0xCAC2u
#define CHUNK_TYPE_DONT_CARE 0xCAC3u
#define CHUNK_TYPE_CRC32     0xCAC4u

#define IO_BUF_SIZE (4u * 1024u * 1024u)

static uint16_t rd_le16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t rd_le32(const uint8_t *p) {
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static int read_exact(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t left = len;
    while (left > 0) {
        ssize_t n = read(fd, p, left);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) {
            errno = EPIPE;
            return -1;
        }
        p += (size_t)n;
        left -= (size_t)n;
    }
    return 0;
}

static int skip_exact(int fd, uint64_t len, uint8_t *scratch, size_t scratch_sz) {
    while (len > 0) {
        size_t chunk = (len > scratch_sz) ? scratch_sz : (size_t)len;
        if (read_exact(fd, scratch, chunk) != 0) return -1;
        len -= chunk;
    }
    return 0;
}

static int write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t left = len;
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += (size_t)n;
        left -= (size_t)n;
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "Usage: %s <sparse_in | -> <raw_out>\n", argv[0]);
        return 1;
    }

    const char *in_path = argv[1];
    const char *out_path = argv[2];
    int in_is_stdin = (strcmp(in_path, "-") == 0);

    int in_fd = in_is_stdin ? STDIN_FILENO : open(in_path, O_RDONLY);
    if (in_fd < 0) {
        fprintf(stderr, "simg2img: cannot open '%s': %s\n", in_path, strerror(errno));
        return 1;
    }

    int out_fd = open(out_path, O_WRONLY | O_CREAT, 0644);
    if (out_fd < 0) {
        fprintf(stderr, "simg2img: cannot open '%s': %s\n", out_path, strerror(errno));
        if (!in_is_stdin) close(in_fd);
        return 1;
    }

    struct stat out_st;
    int is_reg = (fstat(out_fd, &out_st) == 0 && S_ISREG(out_st.st_mode));
    if (is_reg) {
        if (ftruncate(out_fd, 0) != 0) {
            fprintf(stderr, "simg2img: ftruncate failed: %s\n", strerror(errno));
            close(out_fd);
            if (!in_is_stdin) close(in_fd);
            return 1;
        }
    }

    uint8_t *buf = (uint8_t *)malloc(IO_BUF_SIZE);
    if (buf == NULL) {
        fprintf(stderr, "simg2img: out of memory\n");
        close(out_fd);
        if (!in_is_stdin) close(in_fd);
        return 1;
    }

    uint8_t shdr[SPARSE_HEADER_LEN];
    if (read_exact(in_fd, shdr, sizeof(shdr)) != 0) {
        fprintf(stderr, "simg2img: failed to read sparse header: %s\n", strerror(errno));
        goto fail;
    }

    uint32_t magic = rd_le32(shdr + 0);
    uint16_t major = rd_le16(shdr + 4);
    uint16_t file_hdr_sz = rd_le16(shdr + 8);
    uint16_t chunk_hdr_sz = rd_le16(shdr + 10);
    uint32_t blk_sz = rd_le32(shdr + 12);
    uint32_t total_blks = rd_le32(shdr + 16);
    uint32_t total_chunks = rd_le32(shdr + 20);

    if (magic != SPARSE_HEADER_MAGIC || major != 1 ||
        file_hdr_sz < SPARSE_HEADER_LEN || chunk_hdr_sz < CHUNK_HEADER_LEN ||
        blk_sz == 0 || (blk_sz & 3u) != 0) {
        fprintf(stderr, "simg2img: invalid sparse header (magic=0x%08x ver=%u blk=%u)\n",
                magic, major, blk_sz);
        goto fail;
    }

    if (file_hdr_sz > SPARSE_HEADER_LEN) {
        if (skip_exact(in_fd, file_hdr_sz - SPARSE_HEADER_LEN, buf, IO_BUF_SIZE) != 0) {
            fprintf(stderr, "simg2img: truncated file header\n");
            goto fail;
        }
    }

    uint64_t written_blks = 0;
    for (uint32_t ci = 0; ci < total_chunks; ci++) {
        uint8_t chdr[CHUNK_HEADER_LEN];
        if (read_exact(in_fd, chdr, sizeof(chdr)) != 0) {
            fprintf(stderr, "simg2img: truncated chunk header %u/%u\n", ci, total_chunks);
            goto fail;
        }

        uint16_t ctype = rd_le16(chdr + 0);
        uint32_t chunk_sz = rd_le32(chdr + 4);
        uint32_t total_sz = rd_le32(chdr + 8);

        if (total_sz < chunk_hdr_sz) {
            fprintf(stderr, "simg2img: bogus chunk %u total_sz=%u\n", ci, total_sz);
            goto fail;
        }
        if (chunk_hdr_sz > CHUNK_HEADER_LEN) {
            if (skip_exact(in_fd, chunk_hdr_sz - CHUNK_HEADER_LEN, buf, IO_BUF_SIZE) != 0) {
                fprintf(stderr, "simg2img: truncated extended chunk header %u\n", ci);
                goto fail;
            }
        }

        uint64_t data_sz = (uint64_t)total_sz - chunk_hdr_sz;
        uint64_t out_bytes = (uint64_t)chunk_sz * (uint64_t)blk_sz;

        switch (ctype) {
            case CHUNK_TYPE_RAW:
                if (data_sz != out_bytes) {
                    fprintf(stderr, "simg2img: RAW chunk %u size mismatch\n", ci);
                    goto fail;
                }
                while (out_bytes > 0) {
                    size_t n = (out_bytes > IO_BUF_SIZE) ? IO_BUF_SIZE : (size_t)out_bytes;
                    if (read_exact(in_fd, buf, n) != 0) {
                        fprintf(stderr, "simg2img: read error in RAW chunk %u: %s\n",
                                ci, strerror(errno));
                        goto fail;
                    }
                    if (write_all(out_fd, buf, n) != 0) {
                        fprintf(stderr, "simg2img: write error in RAW chunk %u: %s\n",
                                ci, strerror(errno));
                        goto fail;
                    }
                    out_bytes -= n;
                }
                written_blks += chunk_sz;
                break;

            case CHUNK_TYPE_FILL: {
                if (data_sz != 4u) {
                    fprintf(stderr, "simg2img: FILL chunk %u invalid data_sz\n", ci);
                    goto fail;
                }
                uint8_t pat[4];
                if (read_exact(in_fd, pat, 4) != 0) {
                    fprintf(stderr, "simg2img: failed to read FILL pattern\n");
                    goto fail;
                }
                size_t fill_init = (out_bytes > IO_BUF_SIZE) ? IO_BUF_SIZE : (size_t)out_bytes;
                for (size_t off = 0; off < fill_init; off += 4) {
                    memcpy(buf + off, pat, 4);
                }
                while (out_bytes > 0) {
                    size_t n = (out_bytes > IO_BUF_SIZE) ? IO_BUF_SIZE : (size_t)out_bytes;
                    if (write_all(out_fd, buf, n) != 0) {
                        fprintf(stderr, "simg2img: write error in FILL chunk %u: %s\n",
                                ci, strerror(errno));
                        goto fail;
                    }
                    out_bytes -= n;
                }
                written_blks += chunk_sz;
                break;
            }

            case CHUNK_TYPE_DONT_CARE:
                if (data_sz != 0u) {
                    fprintf(stderr, "simg2img: DONT_CARE chunk %u has payload\n", ci);
                    goto fail;
                }
                if (out_bytes > 0) {
                    if (lseek(out_fd, (off_t)out_bytes, SEEK_CUR) < 0) {
                        fprintf(stderr, "simg2img: lseek failed in DONT_CARE chunk %u: %s\n",
                                ci, strerror(errno));
                        goto fail;
                    }
                }
                written_blks += chunk_sz;
                break;

            case CHUNK_TYPE_CRC32:
                if (data_sz != 4u) {
                    fprintf(stderr, "simg2img: CRC32 chunk %u invalid data_sz\n", ci);
                    goto fail;
                }
                if (skip_exact(in_fd, 4, buf, IO_BUF_SIZE) != 0) {
                    fprintf(stderr, "simg2img: failed to read CRC32 chunk\n");
                    goto fail;
                }
                break;

            default:
                fprintf(stderr, "simg2img: unknown chunk type 0x%04x\n", ctype);
                goto fail;
        }
    }

    if (written_blks != total_blks) {
        fprintf(stderr, "simg2img: warning: wrote %llu blocks, header expected %u\n",
                (unsigned long long)written_blks, total_blks);
    }

    if (is_reg) {
        off_t final_sz = (off_t)((uint64_t)total_blks * (uint64_t)blk_sz);
        if (ftruncate(out_fd, final_sz) != 0) {
            fprintf(stderr, "simg2img: final ftruncate failed: %s\n", strerror(errno));
            goto fail;
        }
    }

    fsync(out_fd);
    free(buf);
    close(out_fd);
    if (!in_is_stdin) close(in_fd);
    return 0;

fail:
    free(buf);
    close(out_fd);
    if (!in_is_stdin) close(in_fd);
    return 1;
}
