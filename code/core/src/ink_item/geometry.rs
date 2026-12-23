//! Points and boxes. Only `+ - * / sqrt` and the mesh's fixed series for sine and
//! cosine, so the same item lands in the same place on every device.

pub(crate) type P = [f64; 2];

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Rect {
    pub x0: f64,
    pub y0: f64,
    pub x1: f64,
    pub y1: f64,
}
impl Rect {
    pub fn centred(c: P, w: f64, h: f64) -> Self {
        Self {
            x0: c[0] - w / 2.0,
            y0: c[1] - h / 2.0,
            x1: c[0] + w / 2.0,
            y1: c[1] + h / 2.0,
        }
    }
    /// The box round some points; panics on none.
    pub fn around(points: &[P]) -> Self {
        let first = Self::centred(points[0], 0.0, 0.0);
        points
            .iter()
            .fold(first, |r, p| r.union(Self::centred(*p, 0.0, 0.0)))
    }
    pub fn width(&self) -> f64 {
        self.x1 - self.x0
    }
    pub fn height(&self) -> f64 {
        self.y1 - self.y0
    }
    pub fn centre(&self) -> P {
        [(self.x0 + self.x1) / 2.0, (self.y0 + self.y1) / 2.0]
    }
    pub fn union(self, o: Self) -> Self {
        Self {
            x0: self.x0.min(o.x0),
            y0: self.y0.min(o.y0),
            x1: self.x1.max(o.x1),
            y1: self.y1.max(o.y1),
        }
    }
    pub fn moved(self, by: P) -> Self {
        Self {
            x0: self.x0 + by[0],
            y0: self.y0 + by[1],
            x1: self.x1 + by[0],
            y1: self.y1 + by[1],
        }
    }
    pub fn grown(self, by: f64) -> Self {
        Self {
            x0: self.x0 - by,
            y0: self.y0 - by,
            x1: self.x1 + by,
            y1: self.y1 + by,
        }
    }
    /// The area two boxes share.
    pub fn overlap(&self, o: &Self) -> f64 {
        (self.x1.min(o.x1) - self.x0.max(o.x0)).max(0.0)
            * (self.y1.min(o.y1) - self.y0.max(o.y0)).max(0.0)
    }
}

pub(crate) fn distance(a: P, b: P) -> f64 {
    let (dx, dy) = (b[0] - a[0], b[1] - a[1]);
    (dx * dx + dy * dy).sqrt()
}

/// A point on an ellipse, `turn` being a fraction of a revolution clockwise (on screen) from three o'clock.
pub(crate) fn on_ellipse(centre: P, rx: f64, ry: f64, turn: f64) -> P {
    let wrapped = turn - (turn + 0.5).floor();
    let (sin, cos) = crate::ink::mesh::sin_cos(wrapped * std::f64::consts::TAU);
    [centre[0] + rx * cos, centre[1] + ry * sin]
}
