//! HTTP `Content-Encoding` decoding for `jawn-web` (A5).
//!
//! `Network::fetch` advertises `Accept-Encoding: gzip, deflate` and decodes a
//! `gzip` or `deflate` (zlib-wrapped or raw) response body before the page,
//! the cache or the download manager ever sees it, then drops the
//! `Content-Encoding`/`Content-Length` headers so page script sees the decoded
//! bytes. The inflater is dependency-free (stored/fixed/dynamic Huffman
//! blocks) and bounded by `max_output`, so a compressed bomb cannot allocate
//! unbounded memory. `deflate` accepts both the zlib wrapper and a raw
//! deflate stream (some servers send the raw form).

/// Decode `body` according to a `Content-Encoding` header value. An unknown
/// or `identity` encoding returns the body unchanged; a gzip/deflate body
/// that fails to decode is an error.
pub fn decode_body(encoding: &str, body: &[u8], max_output: usize) -> Result<Vec<u8>, String> {
    let mut current = body.to_vec();
    for token in encoding.split(',') {
        let token = token.trim().to_ascii_lowercase();
        if token.is_empty() || token == "identity" {
            continue;
        }
        current = match token.as_str() {
            "gzip" | "x-gzip" => decode_gzip(&current, max_output)?,
            "deflate" => decode_deflate(&current, max_output)?,
            other => return Err(format!("unsupported content encoding {other:?}")),
        };
    }
    Ok(current)
}

/// Decode a gzip (RFC 1952) member: header, deflate payload, CRC-32 + ISIZE
/// trailer.
pub fn decode_gzip(data: &[u8], max_output: usize) -> Result<Vec<u8>, String> {
    if data.len() < 18 {
        return Err("gzip stream is too short".to_string());
    }
    if data[0] != 0x1f || data[1] != 0x8b || data[2] != 8 {
        return Err("not a gzip stream".to_string());
    }
    let flags = data[3];
    if flags & 0xe0 != 0 {
        return Err("gzip header has reserved flags set".to_string());
    }
    let mut offset = 10usize;
    if flags & 0x04 != 0 {
        if offset + 2 > data.len() {
            return Err("gzip extra field is truncated".to_string());
        }
        let extra = u16::from_le_bytes([data[offset], data[offset + 1]]) as usize;
        offset += 2 + extra;
    }
    for flag in [0x08u8, 0x10] {
        if flags & flag != 0 {
            let end = data[offset..]
                .iter()
                .position(|&byte| byte == 0)
                .ok_or_else(|| "gzip header string is unterminated".to_string())?;
            offset += end + 1;
        }
    }
    if flags & 0x02 != 0 {
        offset += 2;
    }
    if offset + 8 > data.len() {
        return Err("gzip stream is truncated".to_string());
    }
    let payload_end = data.len() - 8;
    let payload = &data[offset..payload_end];
    let out = inflate_raw(payload, max_output)?;
    let crc = u32::from_le_bytes([
        data[payload_end],
        data[payload_end + 1],
        data[payload_end + 2],
        data[payload_end + 3],
    ]);
    let isize = u32::from_le_bytes([
        data[payload_end + 4],
        data[payload_end + 5],
        data[payload_end + 6],
        data[payload_end + 7],
    ]);
    if crc32(&out) != crc {
        return Err("gzip CRC-32 checksum mismatch".to_string());
    }
    if (out.len() as u32) != isize {
        return Err("gzip length trailer does not match the payload".to_string());
    }
    Ok(out)
}

/// Decode a `deflate` body: a zlib wrapper when it carries a valid header,
/// otherwise a raw deflate stream.
pub fn decode_deflate(data: &[u8], max_output: usize) -> Result<Vec<u8>, String> {
    if data.len() >= 6 {
        let cmf = data[0];
        let flg = data[1];
        let zlib_header = cmf & 0x0f == 8
            && (cmf >> 4) <= 7
            && (((cmf as u16) << 8) | flg as u16) % 31 == 0
            && flg & 0x20 == 0;
        if zlib_header {
            let payload_end = data.len() - 4;
            let out = inflate_raw(&data[2..payload_end], max_output)?;
            let expected = u32::from_be_bytes([
                data[payload_end],
                data[payload_end + 1],
                data[payload_end + 2],
                data[payload_end + 3],
            ]);
            if adler32(&out) != expected {
                return Err("zlib Adler-32 checksum mismatch".to_string());
            }
            return Ok(out);
        }
    }
    inflate_raw(data, max_output)
}

/// Encode `data` as raw DEFLATE stored blocks (BFINAL=1 on the last block).
pub fn deflate_raw(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    if data.is_empty() {
        out.extend_from_slice(&[0x01, 0x00, 0x00, 0xff, 0xff]);
        return out;
    }
    let chunks: Vec<&[u8]> = data.chunks(65_535).collect();
    for (index, chunk) in chunks.iter().enumerate() {
        let final_block = index + 1 == chunks.len();
        out.push(if final_block { 0x01 } else { 0x00 });
        let len = chunk.len() as u16;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&(!len).to_le_bytes());
        out.extend_from_slice(chunk);
    }
    out
}

/// Produce a raw DEFLATE stream with a sync-flush tail (untrimmed).
pub fn deflate_stored(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    for chunk in data.chunks(65_535) {
        out.push(0x00);
        let len = chunk.len() as u16;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&(!len).to_le_bytes());
        out.extend_from_slice(chunk);
    }
    out.extend_from_slice(&[0x00, 0x00, 0x00, 0xff, 0xff]);
    out
}

/// RFC 7692 permessage-deflate compression with the trailing sync-flush
/// marker removed as the extension requires.
pub fn permessage_deflate_compress(data: &[u8]) -> Vec<u8> {
    let mut raw = deflate_stored(data);
    raw.truncate(raw.len() - 4);
    raw
}

/// RFC 7692 permessage-deflate decompression with a bounded output.
pub fn permessage_deflate_decompress(data: &[u8], max_output: usize) -> Result<Vec<u8>, String> {
    let mut raw = Vec::with_capacity(data.len() + 9);
    raw.extend_from_slice(data);
    raw.extend_from_slice(&[0x00, 0x00, 0xff, 0xff]);
    raw.extend_from_slice(&[0x01, 0x00, 0x00, 0xff, 0xff]);
    inflate_raw(&raw, max_output)
}

/// Inflate a raw DEFLATE (RFC 1951) stream, stopping once `max_output` bytes
/// would be exceeded.
pub fn inflate_raw(data: &[u8], max_output: usize) -> Result<Vec<u8>, String> {
    let mut reader = BitReader { data, bit: 0 };
    let mut out = Vec::new();
    loop {
        let final_block = reader.read_bit()? != 0;
        let block_type = reader.read_bits(2)?;
        match block_type {
            0 => {
                reader.align_byte();
                let length = reader.read_aligned_u16()? as usize;
                let complement = reader.read_aligned_u16()?;
                if length as u16 != !complement {
                    return Err("stored deflate block has a bad length".to_string());
                }
                reader.copy_aligned(&mut out, length, max_output)?;
            }
            1 => {
                let lit = fixed_literal_huffman();
                let dist = fixed_distance_huffman();
                decode_deflate_block(&mut reader, &lit, &dist, &mut out, max_output)?;
            }
            2 => {
                let (lit, dist) = dynamic_huffman(&mut reader)?;
                decode_deflate_block(&mut reader, &lit, &dist, &mut out, max_output)?;
            }
            _ => return Err("deflate block type is invalid".to_string()),
        }
        if final_block {
            break;
        }
    }
    Ok(out)
}

struct BitReader<'a> {
    data: &'a [u8],
    bit: usize,
}

impl<'a> BitReader<'a> {
    fn read_bit(&mut self) -> Result<u32, String> {
        let byte = self.bit / 8;
        if byte >= self.data.len() {
            return Err("deflate stream ended early".to_string());
        }
        let value = (self.data[byte] >> (self.bit % 8)) & 1;
        self.bit += 1;
        Ok(value as u32)
    }

    fn read_bits(&mut self, count: u32) -> Result<u32, String> {
        let mut value = 0u32;
        for index in 0..count {
            value |= self.read_bit()? << index;
        }
        Ok(value)
    }

    fn align_byte(&mut self) {
        if self.bit % 8 != 0 {
            self.bit += 8 - (self.bit % 8);
        }
    }

    fn read_aligned_u16(&mut self) -> Result<u16, String> {
        let byte = self.bit / 8;
        if byte + 2 > self.data.len() {
            return Err("deflate stream ended early".to_string());
        }
        let value = u16::from_le_bytes([self.data[byte], self.data[byte + 1]]);
        self.bit += 16;
        Ok(value)
    }

    fn copy_aligned(
        &mut self,
        out: &mut Vec<u8>,
        length: usize,
        max_output: usize,
    ) -> Result<(), String> {
        let byte = self.bit / 8;
        if byte + length > self.data.len() {
            return Err("stored deflate block runs past the stream".to_string());
        }
        if out.len() + length > max_output {
            return Err("decoded body exceeds the response size limit".to_string());
        }
        out.extend_from_slice(&self.data[byte..byte + length]);
        self.bit += length * 8;
        Ok(())
    }
}

struct Huffman {
    counts: [u16; 16],
    symbols: Vec<u16>,
}

impl Huffman {
    fn new(lengths: &[u8]) -> Result<Huffman, String> {
        let mut counts = [0u16; 16];
        for &length in lengths {
            if length as usize >= 16 {
                return Err("deflate code length is out of range".to_string());
            }
            if length > 0 {
                counts[length as usize] += 1;
            }
        }
        let mut offsets = [0usize; 16];
        let mut total = 0usize;
        for length in 1..16 {
            offsets[length] = total;
            total += counts[length] as usize;
        }
        let mut symbols = vec![0u16; total];
        let mut next = offsets;
        for (symbol, &length) in lengths.iter().enumerate() {
            if length > 0 {
                symbols[next[length as usize]] = symbol as u16;
                next[length as usize] += 1;
            }
        }
        Ok(Huffman { counts, symbols })
    }

    fn decode(&self, reader: &mut BitReader) -> Result<u16, String> {
        let mut code: i32 = 0;
        let mut first: i32 = 0;
        let mut index: i32 = 0;
        for length in 1..=15 {
            code |= reader.read_bit()? as i32;
            let count = self.counts[length] as i32;
            if code - count < first {
                let symbol = self.symbols[(index + (code - first)) as usize];
                return Ok(symbol);
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        Err("invalid deflate Huffman code".to_string())
    }
}

fn fixed_literal_huffman() -> Huffman {
    let mut lengths = [0u8; 288];
    for item in lengths.iter_mut().take(144) {
        *item = 8;
    }
    for item in lengths.iter_mut().take(256).skip(144) {
        *item = 9;
    }
    for item in lengths.iter_mut().take(280).skip(256) {
        *item = 7;
    }
    for item in lengths.iter_mut().skip(280) {
        *item = 8;
    }
    Huffman::new(&lengths).expect("fixed literal lengths are valid")
}

fn fixed_distance_huffman() -> Huffman {
    Huffman::new(&[5u8; 32]).expect("fixed distance lengths are valid")
}

fn dynamic_huffman(reader: &mut BitReader) -> Result<(Huffman, Huffman), String> {
    let hlit = reader.read_bits(5)? as usize + 257;
    let hdist = reader.read_bits(5)? as usize + 1;
    let hclen = reader.read_bits(4)? as usize + 4;
    if hlit > 286 || hdist > 30 {
        return Err("dynamic deflate tree is too large".to_string());
    }
    const ORDER: [usize; 19] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
    ];
    let mut code_lengths = [0u8; 19];
    for &position in ORDER.iter().take(hclen) {
        code_lengths[position] = reader.read_bits(3)? as u8;
    }
    let code_huffman = Huffman::new(&code_lengths)?;
    let total = hlit + hdist;
    let mut lengths = Vec::with_capacity(total);
    while lengths.len() < total {
        let symbol = code_huffman.decode(reader)?;
        match symbol {
            0..=15 => lengths.push(symbol as u8),
            16 => {
                if lengths.is_empty() {
                    return Err("deflate repeat has no previous code length".to_string());
                }
                let previous = *lengths.last().expect("checked non-empty");
                let repeat = reader.read_bits(2)? as usize + 3;
                for _ in 0..repeat {
                    lengths.push(previous);
                }
            }
            17 => {
                let repeat = reader.read_bits(3)? as usize + 3;
                for _ in 0..repeat {
                    lengths.push(0);
                }
            }
            18 => {
                let repeat = reader.read_bits(7)? as usize + 11;
                for _ in 0..repeat {
                    lengths.push(0);
                }
            }
            _ => return Err("unknown code-length symbol".to_string()),
        }
    }
    if lengths.len() > total {
        return Err("dynamic deflate code lengths overrun the tree".to_string());
    }
    let literal = Huffman::new(&lengths[..hlit])?;
    let distance = Huffman::new(&lengths[hlit..])?;
    Ok((literal, distance))
}

const LENGTH_BASE: [u16; 29] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115,
    131, 163, 195, 227, 258,
];
const LENGTH_EXTRA: [u8; 29] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
];
const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
    2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];
const DIST_EXTRA: [u8; 30] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12,
    12, 13,
];

fn decode_deflate_block(
    reader: &mut BitReader,
    literal: &Huffman,
    distance: &Huffman,
    out: &mut Vec<u8>,
    max_output: usize,
) -> Result<(), String> {
    loop {
        let symbol = literal.decode(reader)?;
        match symbol {
            0..=255 => {
                if out.len() >= max_output {
                    return Err("decoded body exceeds the response size limit".to_string());
                }
                out.push(symbol as u8);
            }
            256 => return Ok(()),
            257..=285 => {
                let index = (symbol - 257) as usize;
                let mut length = LENGTH_BASE[index] as usize;
                let extra = LENGTH_EXTRA[index] as u32;
                if extra > 0 {
                    length += reader.read_bits(extra)? as usize;
                }
                let dist_symbol = distance.decode(reader)? as usize;
                if dist_symbol >= 30 {
                    return Err("deflate distance symbol is invalid".to_string());
                }
                let mut dist = DIST_BASE[dist_symbol] as usize;
                let dist_extra = DIST_EXTRA[dist_symbol] as u32;
                if dist_extra > 0 {
                    dist += reader.read_bits(dist_extra)? as usize;
                }
                if dist > out.len() {
                    return Err("deflate back-reference before the start".to_string());
                }
                if out.len() + length > max_output {
                    return Err("decoded body exceeds the response size limit".to_string());
                }
                for _ in 0..length {
                    let byte = out[out.len() - dist];
                    out.push(byte);
                }
            }
            _ => return Err("deflate literal/length symbol is invalid".to_string()),
        }
    }
}

fn adler32(data: &[u8]) -> u32 {
    let mut a: u32 = 1;
    let mut b: u32 = 0;
    for &byte in data {
        a = (a + byte as u32) % 65521;
        b = (b + a) % 65521;
    }
    (b << 16) | a
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

#[cfg(test)]
mod tests {
    use super::*;

    /// gzip.compress(b"hello compressed world", mtime=0)
    fn gzip_hello() -> Vec<u8> {
        vec![
            31, 139, 8, 0, 0, 0, 0, 0, 2, 255, 203, 72, 205, 201, 201, 87, 72, 206, 207, 45, 40,
            74, 45, 46, 78, 77, 81, 40, 207, 47, 202, 73, 1, 0, 161, 45, 148, 83, 22, 0, 0, 0,
        ]
    }

    /// zlib.compress(b"hello compressed world")
    fn zlib_hello() -> Vec<u8> {
        vec![
            120, 156, 203, 72, 205, 201, 201, 87, 72, 206, 207, 45, 40, 74, 45, 46, 78, 77, 81,
            40, 207, 47, 202, 73, 1, 0, 99, 133, 8, 178,
        ]
    }

    /// Raw deflate (no zlib wrapper) of the same body.
    fn raw_hello() -> Vec<u8> {
        vec![
            203, 72, 205, 201, 201, 87, 72, 206, 207, 45, 40, 74, 45, 46, 78, 77, 81, 40, 207,
            47, 202, 73, 1, 0,
        ]
    }

    #[test]
    fn decodes_gzip_zlib_and_raw_deflate_bodies() {
        let expected = "hello compressed world";
        assert_eq!(decode_gzip(&gzip_hello(), 1024).unwrap(), expected.as_bytes());
        assert_eq!(decode_deflate(&zlib_hello(), 1024).unwrap(), expected.as_bytes());
        assert_eq!(decode_deflate(&raw_hello(), 1024).unwrap(), expected.as_bytes());
        assert_eq!(
            decode_body("gzip", &gzip_hello(), 1024).unwrap(),
            expected.as_bytes()
        );
        assert_eq!(decode_body("identity", b"plain", 1024).unwrap(), b"plain");
        assert_eq!(decode_body("", b"plain", 1024).unwrap(), b"plain");
        assert_eq!(
            decode_body("x-gzip, identity", &gzip_hello(), 1024).unwrap(),
            expected.as_bytes()
        );
    }

    #[test]
    fn rejects_corrupt_bombs_and_unknown_encodings() {
        let mut bad = gzip_hello();
        let last = bad.len() - 6;
        bad[last] ^= 0xff;
        assert!(decode_gzip(&bad, 1024).unwrap_err().contains("CRC-32"));
        assert!(decode_gzip(&gzip_hello()[..10], 1024).is_err());
        assert!(decode_gzip(b"not gzip at all, really", 1024).is_err());
        let mut bad_zlib = zlib_hello();
        let tail = bad_zlib.len() - 1;
        bad_zlib[tail] ^= 0xff;
        assert!(decode_deflate(&bad_zlib, 1024)
            .unwrap_err()
            .contains("Adler-32"));
        // A tiny output cap stops a bomb without allocating past it.
        assert!(decode_gzip(&gzip_hello(), 4)
            .unwrap_err()
            .contains("size limit"));
        assert!(decode_body("br", b"x", 1024).is_err());
    }
}
