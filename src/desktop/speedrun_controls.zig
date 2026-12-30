//! Shared actions for gameplay input and the timer, independent of its library.
pub const TimerAction = enum { split, reset, undo, skip, pause };
pub const Mask = u7;
pub const Action = enum(u3) {
    split,
    reset,
    undo,
    skip,
    pause,
    show,
    retry,

    pub fn mask(self: Action) Mask {
        return @as(Mask, 1) << @intFromEnum(self);
    }

    pub fn timerAction(self: Action) ?TimerAction {
        return switch (self) {
            .split => .split,
            .reset => .reset,
            .undo => .undo,
            .skip => .skip,
            .pause => .pause,
            .show, .retry => null,
        };
    }
};
