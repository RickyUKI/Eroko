//! A Fenwick tree of page heights including gaps. The last gap is excluded
//! from the scrollable extent. Build once at each viewport width, then fix
//! estimates as pages decode. Both a correction and a lookup take O(log n).
pub fn build(values: &mut [f64]) -> bool {
    if values.is_empty()
        || values.len() > i32::MAX as usize
        || values.iter().any(|v| !v.is_finite() || *v <= 0.0)
    {
        return false;
    }
    for i in 0..values.len() {
        let parent = i | (i + 1);
        if parent < values.len() {
            values[parent] += values[i];
            if !values[parent].is_finite() {
                return false;
            }
        }
    }
    true
}

pub fn prefix(tree: &[f64], pages: usize) -> f64 {
    let mut end = pages.min(tree.len());
    let mut sum = 0.0;
    while end > 0 {
        sum += tree[end - 1];
        end &= end - 1;
    }
    sum
}

pub fn replace(tree: &mut [f64], mut page: usize, height: f64) -> bool {
    if page >= tree.len() || !height.is_finite() || height <= 0.0 {
        return false;
    }
    let delta = height - (prefix(tree, page + 1) - prefix(tree, page));
    if !delta.is_finite() || !(prefix(tree, tree.len()) + delta).is_finite() {
        return false;
    }
    while page < tree.len() {
        tree[page] += delta;
        page |= page + 1;
    }
    true
}

pub fn visible(tree: &[f64], gap: f64, scroll: f64, viewport: f64) -> Option<i32> {
    if tree.is_empty()
        || !scroll.is_finite()
        || !viewport.is_finite()
        || viewport <= 0.0
        || !gap.is_finite()
        || gap < 0.0
        || tree.len() > i32::MAX as usize
    {
        return None;
    }
    let total = prefix(tree, tree.len()) - gap;
    if total > viewport && scroll + viewport >= total - 2.0 {
        return Some((tree.len() - 1) as i32);
    }
    let line = scroll + viewport * 0.1;
    let mut page = 0;
    let mut y = 0.0;
    let mut bit = 1usize << tree.len().ilog2();
    while bit != 0 {
        let trial = page + bit;
        if trial < tree.len() && y + tree[trial - 1] <= line {
            y += tree[trial - 1];
            page = trial;
        }
        bit >>= 1;
    }
    Some(page as i32)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn page_boundaries_and_bounce() {
        let mut t = [110.0, 210.0, 85.0];
        assert!(build(&mut t));
        assert_eq!(visible(&t, 10., -80., 100.), Some(0));
        assert_eq!(visible(&t, 10., 100., 100.), Some(1));
        assert_eq!(visible(&t, 10., 293., 100.), Some(2));
        assert_eq!(visible(&t, 10., f64::NAN, 100.), None);
        assert_eq!(visible(&[], 0., 0., 100.), None);
        assert!(!replace(&mut t, 3, 100.));
        assert!(!replace(&mut t, 1, -1.));
        assert_eq!(prefix(&t, 3), 405.);
    }
    #[test]
    fn corrections_agree_with_a_linear_reference() {
        let mut raw: Vec<f64> = (1..=4093).map(|i| (i % 278 + 30) as f64).collect();
        let mut t = raw.clone();
        assert!(build(&mut t));
        for i in 0..700 {
            let at = (i * 93) % raw.len();
            let height = (i % 401 + 25) as f64;
            raw[at] = height;
            assert!(replace(&mut t, at, height));
            let scroll = (i * 1171 % 681001) as f64;
            let mut sum = 0.0;
            let mut expected = 0;
            for (j, h) in raw.iter().enumerate() {
                if sum <= scroll + 50.0 {
                    expected = j;
                }
                sum += h;
            }
            if scroll + 500.0 >= sum - 10.0 {
                expected = raw.len() - 1;
            }
            assert_eq!(prefix(&t, raw.len()), sum);
            assert_eq!(visible(&t, 8.0, scroll, 500.0), Some(expected as i32));
        }
    }
}
