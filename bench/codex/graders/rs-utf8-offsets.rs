use utf8_offsets::{LineIndex, Position, Span};

fn p(line: usize, column: usize) -> Position {
    Position { line, column }
}

#[test]
fn utf16_positions_and_byte_offsets_roundtrip() {
    let index = LineIndex::new("aé🐙\r\n漢字\nfin🐟");
    let boundaries = [
        (0, p(0, 0)), (1, p(0, 1)), (3, p(0, 2)), (7, p(0, 4)),
        (9, p(1, 0)), (12, p(1, 1)), (15, p(1, 2)),
        (16, p(2, 0)), (19, p(2, 3)), (23, p(2, 5)),
    ];
    for (offset, position) in boundaries {
        assert_eq!(index.position(offset), Some(position), "offset {offset}");
        assert_eq!(index.offset(position), Some(offset), "position {position:?}");
    }
}

#[test]
fn rejects_partial_characters_and_columns_outside_the_line() {
    let index = LineIndex::new("aé🐙\r\nnext");
    for offset in [2, 4, 5, 6, 8, 14] {
        assert_eq!(index.position(offset), None, "offset {offset}");
    }
    for position in [p(0, 3), p(0, 5), p(1, 5), p(2, 0), p(1, usize::MAX)] {
        assert_eq!(index.offset(position), None, "position {position:?}");
    }
}

#[test]
fn eof_for_empty_and_terminated_documents() {
    let empty = LineIndex::new("");
    assert_eq!(empty.position(0), Some(p(0, 0)));
    assert_eq!(empty.offset(p(0, 0)), Some(0));
    let terminated = LineIndex::new("é\r\n");
    assert_eq!(terminated.position(4), Some(p(1, 0)));
    assert_eq!(terminated.offset(p(1, 0)), Some(4));
}

#[test]
fn spans_are_end_exclusive_and_reject_invalid_bounds() {
    let index = LineIndex::new("é🐙\r\n字");
    assert_eq!(
        Span::from_offsets(&index, 2..11),
        Some(Span { start: p(0, 1), end: p(1, 1) }),
    );
    assert_eq!(Span::from_offsets(&index, 8..8), Some(Span { start: p(1, 0), end: p(1, 0) }));
    assert_eq!(Span::from_offsets(&index, 1..8), None);
    assert_eq!(Span::from_offsets(&index, 8..2), None);
    assert_eq!(Span::from_offsets(&index, 0..12), None);
}
