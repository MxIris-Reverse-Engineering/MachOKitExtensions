/// The addresses from `start` for `size` bytes, or `nil` when their end would
/// lie past the top of the address space.
///
/// A segment's, section's or mapping's address and size come from the
/// binary, and in a malformed one their sum overflows: the addition that
/// traps took the process down while placing a file or listing its ranges.
/// A range that does not fit is left out, as a malformed part of the image.
func checkedAddressRange<Address: FixedWidthInteger & UnsignedInteger>(startingAt start: Address, size: Address) -> Range<Address>? {
    let (end, overflows) = start.addingReportingOverflow(size)
    return overflows ? nil : start ..< end
}
