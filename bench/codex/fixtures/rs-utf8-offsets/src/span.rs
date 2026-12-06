use crate::LineIndex;
use std::ops::Range;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Position {
    pub line: usize,
    pub column: usize,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Span {
    pub start: Position,
    pub end: Position,
}

impl Span {
    pub fn from_offsets(index: &LineIndex<'_>, range: Range<usize>) -> Option<Self> {
        Some(Self {
            start: index.position(range.start)?,
            end: index.position(range.end.saturating_sub(1))?,
        })
    }
}
