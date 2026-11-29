use anyhow::{ensure, Context, Result};
use image::RgbaImage;
use std::{ffi::c_void, ptr, slice, sync::OnceLock};

// ABI of packages/avif_native/src/avif_shim.c. Dart resolves the bundled
// library for the current platform, including signed Apple frameworks.
type Create = unsafe extern "C" fn(
    *const u8,
    usize,
    *mut *mut c_void,
    *mut i32,
    *mut i32,
    *mut i32,
    *mut f64,
    *mut i32,
) -> i32;
type Next = unsafe extern "C" fn(*mut c_void, *mut *mut u8, *mut i32, *mut i32, *mut f64) -> i32;
type Destroy = unsafe extern "C" fn(*mut c_void);
type Free = unsafe extern "C" fn(*mut u8);

struct Api {
    create: Create,
    next: Next,
    destroy: Destroy,
    free: Free,
}
static API: OnceLock<Api> = OnceLock::new();

/// Called at startup with process-lifetime native functions, before any
/// image worker is started. No Dart callback runs on a Rust worker thread.
///
/// # Safety
/// All four functions must belong to the same bundled avif_native library
/// and remain loaded for the lifetime of this process.
#[no_mangle]
pub unsafe extern "C" fn venera_register_avif_decoder(
    create: Create,
    next: Next,
    destroy: Destroy,
    free: Free,
) {
    API.get_or_init(|| Api {
        create,
        next,
        destroy,
        free,
    });
}

/// Inspect only the major and compatible brands in the ISO BMFF file-type box.
pub(crate) fn is_avif(mut bytes: &[u8]) -> bool {
    while bytes.len() >= 8 {
        let size = u32::from_be_bytes(bytes[..4].try_into().unwrap());
        let (size, header) = match size {
            0 => (bytes.len(), 8),
            1 if bytes.len() >= 16 => {
                let size = u64::from_be_bytes(bytes[8..16].try_into().unwrap());
                let Ok(size) = usize::try_from(size) else {
                    return false;
                };
                (size, 16)
            }
            _ => (size as usize, 8),
        };
        if size < header || size > bytes.len() {
            return false;
        }
        if &bytes[4..8] == b"ftyp" {
            let brands = &bytes[header..size];
            let avif = |brand: &[u8]| brand == b"avif" || brand == b"avis";
            return brands.len() >= 8
                && brands.len() % 4 == 0
                && (avif(&brands[..4]) || brands[8..].chunks_exact(4).any(avif));
        }
        bytes = &bytes[size..];
    }
    false
}

// Script images and PDF pages are single bitmaps. Flutter uses the same
// decoder incrementally for animated display.
pub(crate) fn first_frame(bytes: &[u8]) -> Result<RgbaImage> {
    let api = API.get().context("AVIF decoder has not been initialized")?;
    let mut handle = ptr::null_mut();
    let (mut w, mut h, mut frames, mut duration, mut repeats) = (0, 0, 0, 0.0, 0);
    // The shim copies the input and returns an owned handle on success.
    let status = unsafe {
        (api.create)(
            bytes.as_ptr(),
            bytes.len(),
            &mut handle,
            &mut w,
            &mut h,
            &mut frames,
            &mut duration,
            &mut repeats,
        )
    };
    ensure!(
        status == 0 && !handle.is_null(),
        "Invalid AVIF image (error {status})"
    );
    let result = (|| {
        crate::imaging::dimensions(w.try_into()?, h.try_into()?)?;
        let mut pixels = ptr::null_mut();
        let (mut frame_w, mut frame_h) = (0, 0);
        // A successful next() returns an owned, tightly packed straight RGBA8 frame.
        let status = unsafe {
            (api.next)(
                handle,
                &mut pixels,
                &mut frame_w,
                &mut frame_h,
                &mut duration,
            )
        };
        ensure!(
            status == 0 && !pixels.is_null(),
            "Cannot decode AVIF frame (error {status})"
        );
        let image = if (frame_w, frame_h) == (w, h) {
            let length = w as usize * h as usize * 4; // bounded by dimensions()
            let rgba = unsafe { slice::from_raw_parts(pixels, length) }.to_vec();
            RgbaImage::from_raw(w as u32, h as u32, rgba)
        } else {
            None
        };
        unsafe { (api.free)(pixels) };
        image.context("Invalid AVIF frame dimensions")
    })();
    unsafe { (api.destroy)(handle) };
    result
}

#[cfg(test)]
mod tests {
    use super::is_avif;

    #[test]
    fn recognises_only_aligned_file_type_brands() {
        assert!(is_avif(b"\0\0\0\x08free\0\0\0\x14ftypmif1\0\0\0\0avif"));
        assert!(is_avif(b"\0\0\0\x01ftyp\0\0\0\0\0\0\0\x18avis\0\0\0\0"));
        assert!(!is_avif(b"\0\0\0\x10ftypisomavif"));
        assert!(!is_avif(b"\0\0\0\x14ftypisom\0\0\0\0avi"));
    }
}
