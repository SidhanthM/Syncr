import SyncrMacKit
// Recorded from the note view (updated after removing the companion strip above the canvas). A line changes only when the view is meant to behave differently.
let expectedViewport = """
opened: 0.0,0.0 x1.000 page 1
scrolled down: 0.0,1200.0 x1.000 page 1
scrolled right: 0.0,1200.0 x1.000 page 1
past the top, let go: 0.0,0.0 x1.000 page 1
to the bottom: 0.0,4556.9 x1.000 page 3
pulled past the end: 0.0,4556.9 x1.000 page 3
let go after the pull: 0.0,4556.9 x1.000 page 3
pages asked for at the end: 1
after a short pull: 1
zoom in: 0.0,4556.9 x1.250 page 3
zoom in again: 0.0,4556.9 x1.562 page 3
zoom out: 0.0,4556.9 x1.250 page 3
fit width: 0.0,5242.1 x2.925 page 3
fit height: 0.0,5242.1 x1.287 page 3
fit page: 0.0,5242.1 x1.287 page 3
fit: 0.0,5242.1 x1.287 page 3
go to page 3: 0.0,5242.1 x1.287 page 3
step back: 0.0,2958.6 x1.287 page 2
step past the end: 0.0,5242.1 x1.287 page 3
go to page 1: 535.3,0.0 x1.287 page 1
pad scroll: 575.3,90.0 x1.287 page 1
pad zoom: 575.3,90.0 x1.931 page 1
pad zoom of nothing: 575.3,90.0 x1.931 page 1
visible: 575.3,90.0 2486.3x1591.2
with thumbnails, fit width: 0.0,0.0 x1.000 page 1
without, fit width: 0.0,0.0 x1.000 page 1
flipped: 0.0,0.0 x1.000 page 1
flip to page 2: 4135.3,0.0 x1.287 page 2
flipped, to the row's bottom: 4135.3,675.1 x1.287 page 2
flipped, to the row's side: 8270.5,675.1 x1.287 page 3
pulled sideways: 8270.5,675.1 x1.287 page 3
turned: 8270.5,0.0 x1.287 page 3
pages asked for at the end: 1
turned back: 5287.0,0.0 x1.287 page 2
pages asked for at the end: 1
double: 2691.1,306.6 x1.287 page 1
single: 0.0,0.0 x1.000 page 1
reset: 0.0,0.0 x1.000 page 1
set exactly: 321.0,654.0 x2.250 page 1
document opened: -800.0,0.0 x1.500 page 1
document zoom in: -480.0,0.0 x1.875 page 1
document zoom out: -800.0,0.0 x1.500 page 1
window wider: -1153.1,0.0 x1.500 page 1
document scrolled: -1153.1,520.8 x1.500 page 1
window back, no longer centred: -1153.1,520.8 x1.500 page 1
document view: -800.0,0.0 x1.500 page 1
revealed the end: -800.0,2740.0 x1.500 page 2
revealed the start: -800.0,0.0 x1.500 page 1
document, far left: -1060.0,0.0 x1.500 page 1
document closed: 0.0,0.0 x1.500 page 1
canvas opened: -774.1,-495.4 x3.100 unbounded page -
canvas scrolled: -516.1,-301.9 x3.100 unbounded page -
canvas zoom in: -361.2,-202.8 x3.875 unbounded page -
canvas zoom out: -709.6,-425.8 x2.480 unbounded page -
canvas pad scroll: -609.6,-485.8 x2.480 unbounded page -
canvas pad zoom: -125.8,-176.1 x4.961 unbounded page -
canvas has no end: -125.8,80458.8 x4.961 unbounded page -
canvas fit: -774.1,-495.4 x3.100 unbounded page -
back to the note: 0.0,0.0 x1.000 page 1
"""

let expectedCards = """
no cards: cards [] line tops [260.0 343.0 425.0 508.0 590.0 673.0 755.0]
no cards, for the pad: nothing
three cards: cards [m1 MarginCard -1040.0,264.0,1000.0,146.0; m2 MarginCard 1640.0,879.0,1000.0,146.0; q1 AnswerCard 100.0,514.0,1400.0,249.0] line tops [260.0 343.0 425.0 797.0 879.0 962.0 1044.0]
three cards, for the pad: 0 blocks, m1 -1040.0,264.0; m2 1640.0,879.0; q1 100.0,514.0
layout news after the cards: true
scrolled: cards [m1 MarginCard -1040.0,264.0,1000.0,146.0; m2 MarginCard 1640.0,879.0,1000.0,146.0; q1 AnswerCard 100.0,514.0,1400.0,249.0] line tops [260.0 343.0 425.0 797.0 879.0 962.0 1044.0]
scrolled, for the pad: 0 blocks, m1 -1040.0,264.0; m2 1640.0,879.0; q1 100.0,514.0
an answer starts: cards [m1 MarginCard -1040.0,264.0,1000.0,146.0; m2 MarginCard 1640.0,879.0,1000.0,146.0; q1 AnswerCard 100.0,514.0,1400.0,249.0] line tops [260.0 343.0 425.0 797.0 879.0 1258.0 1340.0]
an answer starts, for the pad: 0 blocks, m1 -1040.0,264.0; m2 1640.0,879.0; q1 100.0,514.0
answering: q2
the answer grows: cards [m1 MarginCard -1040.0,264.0,1000.0,146.0; m2 MarginCard 1640.0,879.0,1000.0,146.0; q1 AnswerCard 100.0,514.0,1400.0,249.0] line tops [260.0 343.0 425.0 797.0 879.0 1147.0 1229.0]
the answer grows, for the pad: 0 blocks, m1 -1040.0,264.0; m2 1640.0,879.0; q1 100.0,514.0
the stream cleared: cards [m1 MarginCard -1040.0,264.0,1000.0,146.0; m2 MarginCard 1640.0,879.0,1000.0,146.0; q1 AnswerCard 100.0,514.0,1400.0,249.0] line tops [260.0 343.0 425.0 797.0 879.0 962.0 1044.0]
the stream cleared, for the pad: 0 blocks, m1 -1040.0,264.0; m2 1640.0,879.0; q1 100.0,514.0
answering: -
one dismissed: cards [m2 MarginCard -1040.0,879.0,1000.0,146.0; q1 AnswerCard 100.0,514.0,1400.0,249.0] line tops [260.0 343.0 425.0 797.0 879.0 962.0 1044.0]
one dismissed, for the pad: 0 blocks, m2 -1040.0,879.0; q1 100.0,514.0
none left: cards [] line tops [260.0 343.0 425.0 508.0 590.0 673.0 755.0]
none left, for the pad: nothing
"""
