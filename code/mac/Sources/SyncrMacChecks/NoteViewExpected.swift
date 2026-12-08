import SyncrMacKit
// Recorded from the note view (updated for no sideways scrolling at the document view's width, for the readable-line-length column, 100 to 2200, and for open pages: one page per note, no paged tools). A line changes only when the view is meant to behave differently.
let expectedViewport = """
opened: 0.0,0.0 x1.000
scrolled down: 0.0,1200.0 x1.000
scrolled right: 480.0,1200.0 x1.000
past the top: 480.0,0.0 x1.000
to the bottom: 480.0,6010.9 x1.000
pushed past the bottom: 480.0,6010.9 x1.000
zoom in: 480.0,6010.9 x1.250
zoom in again: 480.0,6010.9 x1.562
zoom out: 480.0,6010.9 x1.250
fit: 0.0,0.0 x1.000
pad scroll: 40.0,90.0 x1.000
pad zoom: 40.0,90.0 x1.500
pad zoom of nothing: 40.0,90.0 x1.500
visible: 40.0,90.0 3200.0x2048.0
reset: 0.0,0.0 x1.000
set exactly: 321.0,654.0 x2.250
document opened: -450.0,0.0 x1.500
document zoom in: -130.0,0.0 x1.875
document zoom out: -450.0,0.0 x1.500
window wider: -803.1,0.0 x1.500
document scrolled: -803.1,520.8 x1.500
window back, no longer centred: -450.0,520.8 x1.500
document view: -450.0,0.0 x1.500
revealed the end: -450.0,2740.0 x1.500
revealed the start: -450.0,0.0 x1.500
document, far left: -450.0,0.0 x1.500
document closed: 0.0,0.0 x1.500
canvas opened: -774.1,-495.4 x3.100 unbounded
canvas scrolled: -516.1,-301.9 x3.100 unbounded
canvas zoom in: -361.2,-202.8 x3.875 unbounded
canvas zoom out: -709.6,-425.8 x2.480 unbounded
canvas pad scroll: -609.6,-485.8 x2.480 unbounded
canvas pad zoom: -125.8,-176.1 x4.961 unbounded
canvas has no end: -125.8,80458.8 x4.961 unbounded
canvas fit: -774.1,-495.4 x3.100 unbounded
back to the note: 0.0,0.0 x1.000
"""

let expectedCards = """
no cards: cards [] line tops [260.0 343.0 425.0 508.0 590.0 673.0 755.0]
no cards, for the pad: nothing
three cards: cards [m1 ThreadCard -1040.0,264.0,1000.0,379.0; m2 ThreadCard 2340.0,977.0,1000.0,379.0; q1 ThreadCard 100.0,514.0,2100.0,347.0] line tops [260.0 343.0 425.0 895.0 977.0 1060.0 1142.0]
three cards, for the pad: 0 blocks, m1 -1040.0,264.0; m2 2340.0,977.0; q1 100.0,514.0
layout news after the cards: true
scrolled: cards [m1 ThreadCard -1040.0,264.0,1000.0,379.0; m2 ThreadCard 2340.0,977.0,1000.0,379.0; q1 ThreadCard 100.0,514.0,2100.0,347.0] line tops [260.0 343.0 425.0 895.0 977.0 1060.0 1142.0]
scrolled, for the pad: 0 blocks, m1 -1040.0,264.0; m2 2340.0,977.0; q1 100.0,514.0
an answer starts: cards [m1 ThreadCard -1040.0,264.0,1000.0,379.0; m2 ThreadCard 2340.0,977.0,1000.0,379.0; q1 ThreadCard 100.0,514.0,2100.0,347.0] line tops [260.0 343.0 425.0 895.0 977.0 1426.0 1508.0]
an answer starts, for the pad: 0 blocks, m1 -1040.0,264.0; m2 2340.0,977.0; q1 100.0,514.0
answering: q2
the answer grows: cards [m1 ThreadCard -1040.0,264.0,1000.0,379.0; m2 ThreadCard 2340.0,977.0,1000.0,379.0; q1 ThreadCard 100.0,514.0,2100.0,347.0] line tops [260.0 343.0 425.0 895.0 977.0 1315.0 1397.0]
the answer grows, for the pad: 0 blocks, m1 -1040.0,264.0; m2 2340.0,977.0; q1 100.0,514.0
the stream cleared: cards [m1 ThreadCard -1040.0,264.0,1000.0,379.0; m2 ThreadCard 2340.0,977.0,1000.0,379.0; q1 ThreadCard 100.0,514.0,2100.0,347.0] line tops [260.0 343.0 425.0 895.0 977.0 1060.0 1142.0]
the stream cleared, for the pad: 0 blocks, m1 -1040.0,264.0; m2 2340.0,977.0; q1 100.0,514.0
answering: -
one dismissed: cards [m2 ThreadCard -1040.0,977.0,1000.0,379.0; q1 ThreadCard 100.0,514.0,2100.0,347.0] line tops [260.0 343.0 425.0 895.0 977.0 1060.0 1142.0]
one dismissed, for the pad: 0 blocks, m2 -1040.0,977.0; q1 100.0,514.0
none left: cards [] line tops [260.0 343.0 425.0 508.0 590.0 673.0 755.0]
none left, for the pad: nothing
"""
