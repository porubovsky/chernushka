// Rasterize the original PaperCat path directly at each macOS icon resolution.
use std::{fs, path::Path};
#[link(name = "z")]
extern "C" {
    fn compress2(dest: *mut u8, len: *mut usize, src: *const u8, n: usize, level: i32) -> i32;
    fn crc32(crc: u64, src: *const u8, n: u32) -> u64;
}
fn chunk(bytes: &mut Vec<u8>, name: &[u8; 4], body: &[u8]) {
    bytes.extend((body.len() as u32).to_be_bytes());
    let i = bytes.len();
    bytes.extend(name);
    bytes.extend(body);
    let crc = unsafe { crc32(0, bytes[i..].as_ptr(), (4 + body.len()) as u32) } as u32;
    bytes.extend(crc.to_be_bytes());
}
fn main() {
    let dir = Path::new("PaperCat.iconset");
    fs::create_dir_all(dir).unwrap();
    let mut cat = vec![
        (3., 16.),
        (4., 3.),
        (12., 9.),
        (20., 9.),
        (28., 3.),
        (29., 17.),
    ];
    for i in 1..=192 {
        let t = i as f64 / 192.;
        let q = 1. - t;
        cat.push((
            29. * q * q * q + 93. * q * q * t + 3. * q * t * t + 3. * t * t * t,
            17. * q * q * q + 99. * q * q * t + 99. * q * t * t + 16. * t * t * t,
        ))
    }
    for size in [16usize, 32, 64, 128, 256, 512, 1024] {
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        let mut head = (size as u32).to_be_bytes().repeat(2);
        head.extend([8, 6, 0, 0, 0]);
        chunk(&mut png, b"IHDR", &head);
        let mut raw = vec![];
        let ss = if size < 128 { 8 } else { 4 };
        for y in 0..size {
            raw.push(0);
            let mut line = vec![[0u32; 4]; size];
            for dy in 0..ss {
                let sy = (y as f64 + (dy as f64 + 0.5) / ss as f64) / size as f64;
                let v = (sy - 0.5) * 48. + 16.;
                let mut xs = vec![];
                for pair in cat.windows(2) {
                    let ((x1, y1), (x2, y2)) = (pair[0], pair[1]);
                    if (y1 > v) != (y2 > v) {
                        xs.push(x1 + (v - y1) * (x2 - x1) / (y2 - y1))
                    }
                }
                xs.sort_by(f64::total_cmp);
                for (x, pixel) in line.iter_mut().enumerate() {
                    for dx in 0..ss {
                        let sx = (x as f64 + (dx as f64 + 0.5) / ss as f64) / size as f64;
                        let u = (sx - 0.5) * 48. + 16.;
                        let a = ((sx - 0.5).abs() - 0.217).max(0.);
                        let b = ((sy - 0.5).abs() - 0.217).max(0.);
                        if a.powf(2.6) + b.powf(2.6) > 0.20f64.powf(2.6) {
                            continue;
                        }
                        let eye = (16.0..21.).contains(&v)
                            && ((10.0..12.).contains(&u) || (20.0..22.).contains(&u));
                        let black = !eye && xs.partition_point(|z| *z < u) % 2 == 1;
                        let rgb = if black {
                            [48u32, 45, 41]
                        } else {
                            [252, 250, 246]
                        };
                        for k in 0..3 {
                            pixel[k] += rgb[k]
                        }
                        pixel[3] += 1;
                    }
                }
            }
            for [r, g, b, n] in line {
                for c in [r, g, b] {
                    raw.push((c / n.max(1)) as u8)
                }
                raw.push((n * 255 / (ss * ss) as u32) as u8)
            }
        }
        let mut len = raw.len() * 2;
        let mut z = vec![0; len];
        assert_eq!(
            unsafe { compress2(z.as_mut_ptr(), &mut len, raw.as_ptr(), raw.len(), 9) },
            0
        );
        chunk(&mut png, b"IDAT", &z[..len]);
        chunk(&mut png, b"IEND", &[]);
        for n in [16, 32, 128, 256, 512] {
            if n == size || n * 2 == size {
                let suffix = if n == size { "" } else { "@2x" };
                fs::write(dir.join(format!("icon_{n}x{n}{suffix}.png")), &png).unwrap()
            }
        }
    }
    let mut icns = b"icns\0\0\0\0".to_vec();
    for (tag, n, retina) in [
        ("icp4", 16, false),
        ("icp5", 32, false),
        ("icp6", 32, true),
        ("ic07", 128, false),
        ("ic08", 256, false),
        ("ic09", 512, false),
        ("ic10", 512, true),
        ("ic11", 16, true),
        ("ic12", 32, true),
        ("ic13", 128, true),
        ("ic14", 256, true),
    ] {
        let suffix = if retina { "@2x" } else { "" };
        let png = fs::read(dir.join(format!("icon_{n}x{n}{suffix}.png"))).unwrap();
        icns.extend(tag.bytes());
        icns.extend(((png.len() + 8) as u32).to_be_bytes());
        icns.extend(png);
    }
    let len = icns.len() as u32;
    icns[4..8].copy_from_slice(&len.to_be_bytes());
    fs::write("AppIcon.icns", icns).unwrap();
}
