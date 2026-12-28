pub export fn countPairs(rows: u32, columns: u32) u32 {
    var row = rows;
    var count: u32 = 0;
    while (row != 0) : (row -%= 1) {
        var col = columns;
        while (col > 0) : (col -%= 1) {
            if (col <= row) count +%= 1;
        }
    }
    return count;
}
