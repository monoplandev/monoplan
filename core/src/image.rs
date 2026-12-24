//! Which bytes are a picture the notes draw (`spec/notes-plan.md` §5
//! "Images"): PNG, JPEG, GIF and WebP, told by the bytes themselves and
//! never by an attachment's `mime`, which any member of a shared
//! workspace can write. Anything else, SVG included, is a file to be
//! saved and is never opened.
//!
//! No decoding here: the platform draws, and measures.

/// A kind of image that is drawn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageKind {
    Png,
    Jpeg,
    Gif,
    Webp,
}

impl ImageKind {
    pub fn mime(self) -> &'static str {
        match self {
            ImageKind::Png => "image/png",
            ImageKind::Jpeg => "image/jpeg",
            ImageKind::Gif => "image/gif",
            ImageKind::Webp => "image/webp",
        }
    }
}

const PNG: &[u8] = b"\x89PNG\r\n\x1a\n";

/// The kind of drawable image `bytes` start as, if any. The first 12
/// bytes are enough.
pub fn image_kind(bytes: &[u8]) -> Option<ImageKind> {
    if bytes.starts_with(PNG) {
        Some(ImageKind::Png)
    } else if bytes.starts_with(&[0xff, 0xd8, 0xff]) {
        Some(ImageKind::Jpeg)
    } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        Some(ImageKind::Gif)
    } else if bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some(ImageKind::Webp)
    } else {
        None
    }
}

/// Whether the image may move: one that does is uploaded as it is,
/// never shrunk to a still. Any GIF counts (its frames are not
/// counted), a PNG with an `acTL` chunk before its pixels, a WebP whose
/// header says so.
pub fn image_is_animated(bytes: &[u8]) -> bool {
    match image_kind(bytes) {
        Some(ImageKind::Gif) => true,
        Some(ImageKind::Png) => png_is_animated(bytes),
        Some(ImageKind::Webp) => {
            // The extended header's flags, bit 1: animation.
            bytes.len() > 20 && &bytes[12..16] == b"VP8X" && bytes[20] & 0x02 != 0
        }
        Some(ImageKind::Jpeg) | None => false,
    }
}

fn png_is_animated(bytes: &[u8]) -> bool {
    let mut at = PNG.len();
    // Each chunk: length, type, data, CRC.
    while let Some(head) = bytes.get(at..at + 8) {
        let len = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as usize;
        match &head[4..8] {
            b"acTL" => return true,
            b"IDAT" | b"IEND" => return false,
            _ => {}
        }
        at = match at.checked_add(len).and_then(|n| n.checked_add(12)) {
            Some(next) => next,
            None => return false,
        };
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chunk(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut out = (data.len() as u32).to_be_bytes().to_vec();
        out.extend_from_slice(kind);
        out.extend_from_slice(data);
        out.extend_from_slice(&[0; 4]);
        out
    }

    fn png(chunks: &[Vec<u8>]) -> Vec<u8> {
        let mut out = PNG.to_vec();
        out.extend(chunk(b"IHDR", &[0; 13]));
        for c in chunks {
            out.extend_from_slice(c);
        }
        out
    }

    #[test]
    fn kinds_are_told_by_the_bytes() {
        assert_eq!(image_kind(&png(&[])), Some(ImageKind::Png));
        assert_eq!(image_kind(&[0xff, 0xd8, 0xff, 0xe0]), Some(ImageKind::Jpeg));
        assert_eq!(image_kind(b"GIF89a.."), Some(ImageKind::Gif));
        assert_eq!(image_kind(b"RIFF\0\0\0\0WEBPVP8 "), Some(ImageKind::Webp));
        // Not drawn, whatever its entry says.
        assert_eq!(
            image_kind(b"<svg xmlns='http://www.w3.org/2000/svg'/>"),
            None
        );
        assert_eq!(image_kind(b"RIFF\0\0\0\0WAVE"), None);
        assert_eq!(image_kind(b"%PDF-1.7"), None);
        assert_eq!(image_kind(b""), None);
    }

    #[test]
    fn animation_is_told_from_the_head() {
        assert!(image_is_animated(b"GIF89a"));
        assert!(!image_is_animated(&[0xff, 0xd8, 0xff, 0xe0]));
        assert!(!image_is_animated(&png(&[chunk(b"IDAT", &[1, 2, 3])])));
        assert!(image_is_animated(&png(&[
            chunk(b"iCCP", &[0; 40]),
            chunk(b"acTL", &[0; 8]),
            chunk(b"IDAT", &[1]),
        ])));
        // An `acTL` after the pixels is not one.
        assert!(!image_is_animated(&png(&[
            chunk(b"IDAT", &[1]),
            chunk(b"acTL", &[0; 8]),
        ])));
        // A length that runs off the end.
        let mut cut = png(&[]);
        cut.extend_from_slice(&[0xff, 0xff, 0xff, 0xff, b't', b'E', b'X', b't']);
        assert!(!image_is_animated(&cut));

        let mut webp = b"RIFF\0\0\0\0WEBPVP8X".to_vec();
        webp.extend_from_slice(&[10, 0, 0, 0, 0x02, 0, 0, 0]);
        assert!(image_is_animated(&webp));
        webp[20] = 0x10;
        assert!(!image_is_animated(&webp));
        assert!(!image_is_animated(b"RIFF\0\0\0\0WEBPVP8 ........"));
    }
}
