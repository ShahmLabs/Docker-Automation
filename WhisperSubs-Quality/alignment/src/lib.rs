use pyo3::prelude::*;

/// Count each source cue at most once, even across multiple overlapping tracks.
/// Input intervals have positive duration, validated by the SRT parser.
#[pyfunction]
fn aligned_count(source: Vec<(u64, u64)>, mut reference: Vec<(u64, u64)>) -> usize {
    reference.sort_unstable();
    let mut last_end = 0;
    for (_, end) in &mut reference {
        last_end = last_end.max(*end);
        *end = last_end;
    }
    source
        .iter()
        .filter(|&&(start, end)| {
            let n = reference.partition_point(|&(other_start, _)| other_start < end);
            n > 0 && reference[n - 1].1 > start
        })
        .count()
}

#[pymodule]
fn whisper_alignment(module: &Bound<'_, PyModule>) -> PyResult<()> {
    module.add_function(wrap_pyfunction!(aligned_count, module)?)
}
