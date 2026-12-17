//! Generate a display plan without changing persisted source-page numbers.
#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct Spread {
    pub first: i32,
    pub second: i32,
    pub half: u8,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Layout {
    pub dual: bool,
    pub single_cover: bool,
    pub split: bool,
    pub rtl: bool,
}

impl Layout {
    pub fn capacity(self, count: usize) -> Option<usize> {
        i32::try_from(count).ok()?;
        count.checked_mul(if self.split && !self.dual { 2 } else { 1 })
    }

    pub fn arrange(self, aspects: &[f64], output: &mut [Spread]) -> Option<usize> {
        if output.len() < self.capacity(aspects.len())? {
            return None;
        }
        let mut source = 0;
        let mut cursor = 0;
        while let Some(&ratio) = aspects.get(source) {
            let first = source as i32;
            let mut row = Spread {
                first,
                second: -1,
                half: 0,
            };
            if self.dual {
                let cover = self.single_cover && source == 0;
                if !cover && ratio <= 1.0 && aspects.get(source + 1).is_some_and(|&n| n <= 1.0) {
                    row.second = first + 1;
                    source += 1;
                }
            } else if self.split && ratio > 1.0 {
                let (leading, trailing) = if self.rtl { (2, 1) } else { (1, 2) };
                output[cursor] = Spread {
                    half: leading,
                    ..row
                };
                cursor += 1;
                row.half = trailing;
            }
            output[cursor] = row;
            cursor += 1;
            source += 1;
        }
        Some(cursor)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pages(layout: Layout, aspects: &[f64]) -> Vec<(i32, i32, u8)> {
        let mut out = vec![Spread::default(); layout.capacity(aspects.len()).unwrap()];
        let n = layout.arrange(aspects, &mut out).unwrap();
        out[..n]
            .iter()
            .map(|p| (p.first, p.second, p.half))
            .collect()
    }

    #[test]
    fn cover_and_landscape_keep_their_own_spreads() {
        let dual = Layout {
            dual: true,
            single_cover: true,
            split: true,
            rtl: true,
        };
        assert_eq!(
            pages(dual, &[0.75, 1.0, 0.9, 1.5, 0.6]),
            [(0, -1, 0), (1, 2, 0), (3, -1, 0), (4, -1, 0)]
        );
        assert_eq!(dual.arrange(&[0.5], &mut []), None);
        assert_eq!(dual.arrange(&[], &mut []), Some(0));
    }

    #[test]
    fn rtl_changes_split_order_but_not_page_identity() {
        let split = Layout {
            split: true,
            ..Layout::default()
        };
        assert_eq!(
            pages(split, &[1.5, 0.7]),
            [(0, -1, 1), (0, -1, 2), (1, -1, 0)]
        );
        assert_eq!(
            pages(Layout { rtl: true, ..split }, &[1.5]),
            [(0, -1, 2), (0, -1, 1)]
        );
        assert_eq!(split.capacity(usize::MAX), None);
    }

    #[test]
    fn each_page_is_covered_in_input_order_for_all_modes() {
        for mask in 0..16 {
            let mode = Layout {
                dual: mask & 1 != 0,
                single_cover: mask & 2 != 0,
                split: mask & 4 != 0,
                rtl: mask & 8 != 0,
            };
            for shape in 0..128 {
                let ratios: Vec<_> = (0..7)
                    .map(|i| if shape & (1 << i) == 0 { 0.7 } else { 1.4 })
                    .collect();
                let mut ids = Vec::new();
                for (a, b, _) in pages(mode, &ratios) {
                    ids.push(a);
                    if b != -1 {
                        ids.push(b);
                    }
                }
                ids.dedup();
                assert_eq!(ids, [0, 1, 2, 3, 4, 5, 6]);
            }
        }
    }
}
