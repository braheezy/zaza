//! Models the carry output of the ARM7TDMI long multiplier.

// ARM7TDMI exposes a bit of the carry-save adder through the barrel shifter.
// Hardware model: https://bmchtech.github.io/post/multiply/
pub fn longMultiplyCarry(rm: u32, rs: u32, accumulator: u64, signed: bool, iterations: u8) bool {
    const multiplicand: u34 = if (signed) @bitCast(@as(i34, @as(i32, @bitCast(rm)))) else rm;
    var digits: u34 = if (signed) @bitCast(@as(i34, @as(i32, @bitCast(rs)))) else rs;
    var sum: u33 = @truncate(accumulator >> 1);
    var carry: u33 = if (rs & 1 != 0) @truncate(~multiplicand >> 1) else 0;
    var high_accumulator = accumulator >> 34;

    // Four overlapping radix-4 Booth digits consume one multiplier byte.
    for (0..@as(usize, iterations) * 4) |_| {
        const addend: u34 = switch (@as(u3, @truncate(digits))) {
            0, 7 => 0,
            1, 2 => multiplicand,
            3 => multiplicand << 1,
            4 => ~(multiplicand << 1),
            5, 6 => ~multiplicand,
        };
        const operand: u33 = @truncate(addend);
        const majority = (sum & carry) | ((sum ^ carry) & operand);
        // Feed the next accumulator and sign-extension bits into the top of
        // the array as the two finished low bits leave each stage.
        const extension = (high_accumulator & 1) + (~carry >> 32) + (~addend >> 33);
        sum = ((sum ^ carry ^ operand) >> 2) | @as(u33, @truncate(extension << 31));
        carry = (majority >> 1) | (@as(u33, @truncate(~high_accumulator >> 1)) << 32);
        high_accumulator >>= 2;
        digits >>= 2;
    }

    // Early termination aligns to the low word, a full multiply to the high word.
    const bit: u5 = @intCast(if (iterations == 4) 30 else 30 - iterations * 8);
    return (carry >> bit) & 1 != 0;
}
