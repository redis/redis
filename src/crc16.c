#include "server.h"

/*
 * Copyright 2001-2010 Georges Menie (www.menie.org)
 * Copyright 2010-current Redis Ltd.
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 *
 *     * Redistributions of source code must retain the above copyright
 *       notice, this list of conditions and the following disclaimer.
 *     * Redistributions in binary form must reproduce the above copyright
 *       notice, this list of conditions and the following disclaimer in the
 *       documentation and/or other materials provided with the distribution.
 *     * Neither the name of the University of California, Berkeley nor the
 *       names of its contributors may be used to endorse or promote products
 *       derived from this software without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE REGENTS AND CONTRIBUTORS ``AS IS'' AND ANY
 * EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
 * WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
 * DISCLAIMED.  IN NO EVENT SHALL THE REGENTS AND CONTRIBUTORS BE LIABLE FOR ANY
 * DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
 * (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
 * LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
 * ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
 * SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

/* CRC-16/XMODEM: polynomial 0x1021, initial value 0, no reflection or final
 * XOR. The check value for "123456789" is 0x31c3. */

/* Row n gives the CRC of a byte followed by n zero bytes. CRC is linear
 * over XOR, so each row can be expanded from its eight one-bit entries. */
#define CRC16_T1(x,a) (x), (x) ^ (a)
#define CRC16_T2(x,a,b) CRC16_T1(x,a), CRC16_T1((x) ^ (b),a)
#define CRC16_T3(x,a,b,c) CRC16_T2(x,a,b), CRC16_T2((x) ^ (c),a,b)
#define CRC16_T4(x,a,b,c,d) CRC16_T3(x,a,b,c), CRC16_T3((x) ^ (d),a,b,c)
#define CRC16_T5(x,a,b,c,d,e) CRC16_T4(x,a,b,c,d), CRC16_T4((x) ^ (e),a,b,c,d)
#define CRC16_T6(x,a,b,c,d,e,f) CRC16_T5(x,a,b,c,d,e), CRC16_T5((x) ^ (f),a,b,c,d,e)
#define CRC16_T7(x,a,b,c,d,e,f,g) CRC16_T6(x,a,b,c,d,e,f), CRC16_T6((x) ^ (g),a,b,c,d,e,f)
#define CRC16_T8(x,a,b,c,d,e,f,g,h) CRC16_T7(x,a,b,c,d,e,f,g), CRC16_T7((x) ^ (h),a,b,c,d,e,f,g)

static const uint16_t crc16tab[8][256] = {
    {CRC16_T8(0, 0x1021, 0x2042, 0x4084, 0x8108, 0x1231, 0x2462, 0x48c4, 0x9188)},
    {CRC16_T8(0, 0x3331, 0x6662, 0xccc4, 0x89a9, 0x0373, 0x06e6, 0x0dcc, 0x1b98)},
    {CRC16_T8(0, 0x3730, 0x6e60, 0xdcc0, 0xa9a1, 0x4363, 0x86c6, 0x1dad, 0x3b5a)},
    {CRC16_T8(0, 0x76b4, 0xed68, 0xcaf1, 0x85c3, 0x1ba7, 0x374e, 0x6e9c, 0xdd38)},
    {CRC16_T8(0, 0xaa51, 0x4483, 0x8906, 0x022d, 0x045a, 0x08b4, 0x1168, 0x22d0)},
    {CRC16_T8(0, 0x45a0, 0x8b40, 0x06a1, 0x0d42, 0x1a84, 0x3508, 0x6a10, 0xd420)},
    {CRC16_T8(0, 0xb861, 0x60e3, 0xc1c6, 0x93ad, 0x377b, 0x6ef6, 0xddec, 0xabf9)},
    {CRC16_T8(0, 0x47d3, 0x8fa6, 0x0f6d, 0x1eda, 0x3db4, 0x7b68, 0xf6d0, 0xfd81)}
};

#undef CRC16_T8
#undef CRC16_T7
#undef CRC16_T6
#undef CRC16_T5
#undef CRC16_T4
#undef CRC16_T3
#undef CRC16_T2
#undef CRC16_T1

uint16_t crc16(const char *buf, int len) {
    const unsigned char *p = (const unsigned char *)buf;
    uint16_t crc = 0;
    while (len >= 8) {
        /* Byte indexing is independent of host endianness and alignment.
         * XOR the previous CRC into the first two bytes, MSB first. */
        crc = crc16tab[7][p[0] ^ (crc >> 8)] ^ crc16tab[6][p[1] ^ (crc & 0xff)] ^
              crc16tab[5][p[2]] ^ crc16tab[4][p[3]] ^ crc16tab[3][p[4]] ^
              crc16tab[2][p[5]] ^ crc16tab[1][p[6]] ^ crc16tab[0][p[7]];
        p += 8;
        len -= 8;
    }
    for (; len > 0; len--)
        crc = (uint16_t)((crc << 8) ^ crc16tab[0][(crc >> 8) ^ *p++]);
    return crc;
}
