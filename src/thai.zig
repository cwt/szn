const std = @import("std");
const testing = std.testing;
const char_width = @import("char_width.zig");
const Cell = @import("grid.zig").Cell;

/// Returns true if cp is in the Thai block (U+0E00–U+0E7F).
pub fn isThai(cp: u21) bool {
    return cp >= 0x0E00 and cp <= 0x0E7F;
}

/// Returns true if cp is in the Lao block (U+0E80–U+0EFF).
pub fn isLao(cp: u21) bool {
    return cp >= 0x0E80 and cp <= 0x0EFF;
}

/// Returns true if cp is in the Thai or Lao Tai script block (U+0E00–U+0EFF).
pub fn isThaiOrLao(cp: u21) bool {
    return cp >= 0x0E00 and cp <= 0x0EFF;
}

/// Returns true if cp is a Thai or Lao combining mark (GC=Mn, zero-width).
///
/// These marks attach above or below a base character and are stored
/// in the comb1/comb2 fields of the preceding Cell.
///
/// Note: FONGMAN (U+0E4F) is punctuation (GC=Po), not a combining mark.
/// SARA AM (U+0E33 / U+0EB3) is a precomposed vowel (GC=Lo), not a combining mark.
pub fn isThaiCombining(cp: u21) bool {
    return switch (cp) {
        // Thai combining marks
        0x0E31, // MAI HAN AKAT      ◌ั
        0x0E34, // SARA I             ◌ิ
        0x0E35, // SARA II            ◌ี
        0x0E36, // SARA UE            ◌ึ
        0x0E37, // SARA UEE           ◌ื
        0x0E38, // SARA U             ◌ุ
        0x0E39, // SARA UU            ◌ู
        0x0E3A, // PHINTHU            ◌ฺ
        0x0E47, // MAITAIKHU          ◌็
        0x0E48, // MAI EK             ◌่
        0x0E49, // MAI THO            ◌้
        0x0E4A, // MAI TRI            ◌๊
        0x0E4B, // MAI CHATTAWA       ◌๋
        0x0E4C, // THANTHAKHAT        ◌์
        0x0E4D, // NIKHAHIT           ◌ํ
        0x0E4E, // YAMAKKAN           ◌๎

        // Lao combining marks
        0x0EB1, // MAI KAN            ◌ັ
        0x0EB4, // SARA I             ◌ິ
        0x0EB5, // SARA II            ◌ີ
        0x0EB6, // SARA Y             ◌ຶ
        0x0EB7, // SARA YY            ◌ື
        0x0EB8, // SARA U             ◌ຸ
        0x0EB9, // SARA UU            ◌ູ
        0x0EBA, // ASR                ◌຺
        0x0EBB, // MAI KON            ◌ົ
        0x0EBC, // SEMIVOWEL LO       ◌ຼ
        0x0EC7, // MAITAIKHU          ◌็
        0x0EC8, // MAI EK             ◌່
        0x0EC9, // MAI THO            ◌້
        0x0ECA, // MAI TI             ◌໊
        0x0ECB, // MAI CATAWA         ◌໋
        0x0ECC, // CANCELLATION MARK  ◌໌
        0x0ECD, // NIKHAHIT           ◌ໍ
        0x0ECE, // YAMAKKAN           ◌໎
        => true,
        else => false,
    };
}
pub const isLaoCombining = isThaiCombining;

/// Returns true if cp is a Thai or Lao leading vowel.
///
/// These appear before the base consonant in a syllable:
///   Thai: เ(U+0E40) แ(U+0E41) โ(U+0E42) ใ(U+0E43) ไ(U+0E44)
///   Lao:  ເ(U+0EC0) ແ(U+0EC1) ໂ(U+0EC2) ໃ(U+0EC3) ໄ(U+0EC4)
pub fn isThaiLeadingVowel(cp: u21) bool {
    return (cp >= 0x0E40 and cp <= 0x0E44) or (cp >= 0x0EC0 and cp <= 0x0EC4);
}
pub const isLaoLeadingVowel = isThaiLeadingVowel;

/// Returns true if cp is a Thai or Lao following vowel.
///
/// These appear after the base consonant:
///   Thai:
///     U+0E30  SARA A        ◌ะ
///     U+0E31  MAI HAN AKAT  ◌ั
///     U+0E32  SARA AA       ◌า
///     U+0E33  SARA AM       ◌ำ
///     U+0E45  LAKKHANGYAO   ๅ
///   Lao:
///     U+0EB0  SARA A        ◌ະ
///     U+0EB1  MAI KAN       ◌ັ
///     U+0EB2  SARA AA       ◌າ
///     U+0EB3  SARA AM       ◌ຳ
pub fn isThaiFollowingVowel(cp: u21) bool {
    return switch (cp) {
        0x0E30, 0x0E31, 0x0E32, 0x0E33, 0x0E45, 0x0EB0, 0x0EB1, 0x0EB2, 0x0EB3 => true,
        else => false,
    };
}
pub const isLaoFollowingVowel = isThaiFollowingVowel;

/// Returns true if cp is a Thai or Lao right-attaching mark.
///
/// These attach to the preceding base/vowel cell and must never be
/// split onto a new line. They occupy their own cell (width 1) but
/// form a single visual cluster with the preceding character:
///   Thai: U+0E2F PAIYANNOI ฯ, U+0E46 MAI YAMOK ๆ
///   Lao:  U+0EAF ELLIPSIS  ຯ, U+0EC6 KO LA     ໆ
pub fn isThaiRightAttaching(cp: u21) bool {
    return switch (cp) {
        0x0E2F, 0x0E46, 0x0EAF, 0x0EC6 => true,
        else => false,
    };
}
pub const isLaoRightAttaching = isThaiRightAttaching;

/// Returns true if cp is a Thai or Lao base character (width 1, non-vowel,
/// non-combining, non-attaching).
///
/// A base is any Thai or Lao codepoint with width 1 that is not a combining mark,
/// leading vowel, following vowel, or right-attaching mark. This includes
/// consonants, digits, and currency symbols.
pub fn isThaiBase(cp: u21) bool {
    return isThaiOrLao(cp) and
        !isThaiCombining(cp) and
        !isThaiLeadingVowel(cp) and
        !isThaiFollowingVowel(cp) and
        !isThaiRightAttaching(cp) and
        char_width.charWidth(cp) == 1;
}
pub const isLaoBase = isThaiBase;

/// Returns true if the cell contains MAI HAN AKAT (Thai U+0E31) or MAI KAN (Lao U+0EB1)
/// either as its main character or as a combining mark in comb1/comb2.
pub fn cellHasMaiHanAkat(cell: Cell) bool {
    if (cell.char == 0x0E31 or cell.char == 0x0EB1) return true;
    if (cell.comb1 != 0) {
        const cp = char_width.combiningCodepoint(cell.comb1);
        if (cp == 0x0E31 or cp == 0x0EB1) return true;
    }
    if (cell.comb2 != 0) {
        const cp = char_width.combiningCodepoint(cell.comb2);
        if (cp == 0x0E31 or cp == 0x0EB1) return true;
    }
    return false;
}
pub const cellHasMaiKan = cellHasMaiHanAkat;

/// Returns true if cp is an upper or lower Thai or Lao vowel mark.
pub fn isThaiVowelMark(cp: u21) bool {
    return switch (cp) {
        // Thai upper/lower vowel marks
        0x0E31, // MAI HAN AKAT      ◌ั
        0x0E34, // SARA I             ◌ิ
        0x0E35, // SARA II            ◌ี
        0x0E36, // SARA UE            ◌ึ
        0x0E37, // SARA UEE           ◌ื
        0x0E38, // SARA U             ◌ุ
        0x0E39, // SARA UU            ◌ู
        0x0E47, // MAITAIKHU          ◌็

        // Lao upper/lower vowel marks
        0x0EB1, // MAI KAN            ◌ັ
        0x0EB4, // SARA I             ◌ິ
        0x0EB5, // SARA II            ◌ີ
        0x0EB6, // SARA Y             ◌ຶ
        0x0EB7, // SARA YY            ◌ື
        0x0EB8, // SARA U             ◌ຸ
        0x0EB9, // SARA UU            ◌ູ
        0x0EBB, // MAI KON            ◌ົ
        0x0EC7, // MAITAIKHU          ◌็
        => true,
        else => false,
    };
}
pub const isLaoVowelMark = isThaiVowelMark;

/// Returns true if the cell contains an upper or lower Thai or Lao vowel mark
/// (either as its base character if unattached, or in comb1/comb2).
pub fn cellHasVowelMark(cell: Cell) bool {
    if (isThaiVowelMark(cell.char)) return true;
    if (cell.comb1 != 0 and isThaiVowelMark(char_width.combiningCodepoint(cell.comb1))) return true;
    if (cell.comb2 != 0 and isThaiVowelMark(char_width.combiningCodepoint(cell.comb2))) return true;
    return false;
}

/// Returns true if the cell has THANTHAKHAT (Thai U+0E4C / Lao U+0ECC / Garan / Cancellation mark)
/// either as its main character or as a combining mark in comb1/comb2.
pub fn cellHasThanthakhat(cell: Cell) bool {
    if (cell.char == 0x0E4C or cell.char == 0x0ECC) return true;
    if (cell.comb1 != 0) {
        const cp = char_width.combiningCodepoint(cell.comb1);
        if (cp == 0x0E4C or cp == 0x0ECC) return true;
    }
    if (cell.comb2 != 0) {
        const cp = char_width.combiningCodepoint(cell.comb2);
        if (cp == 0x0E4C or cp == 0x0ECC) return true;
    }
    return false;
}

/// Given a position in a sequence of Thai or Lao cells (e.g. at a Thanthakhat coda or
/// right-attaching mark), find the start index of the current syllable or word,
/// bounded below by `min_idx`.
pub fn findThaiSyllableStart(cells: []const Cell, pos: usize, min_idx: usize) usize {
    if (pos <= min_idx) return min_idx;
    var j = pos;
    var first_tai_idx = pos;

    while (j > min_idx) {
        j -= 1;
        const c = cells[j];
        if (!isThaiOrLao(c.char) or c.char == ' ') {
            return first_tai_idx;
        }
        first_tai_idx = j;

        // Leading vowel (เ, แ, โ, ใ, ไ / ເ, ແ, ໂ, ໃ, ໄ) is an unambiguous syllable start.
        if (isThaiLeadingVowel(c.char)) {
            return j;
        }

        // If this cell has a vowel mark, the consonant carrying it is the syllable base.
        if (cellHasVowelMark(c)) {
            // Check for initial consonant cluster (e.g. ปล, กร, คว, พร, ตร, กล / ປລ, ກຣ, ຄວ)
            if (j > min_idx and isClusterPair(cells[j - 1].char, c, if (j + 1 < cells.len) cells[j + 1] else null)) {
                return j - 1;
            }
            return j;
        }

        // If this cell is a following vowel (e.g. า, ะ / າ, ະ), the base consonant precedes it.
        if (isThaiFollowingVowel(c.char)) {
            if (j > min_idx and isThaiBase(cells[j - 1].char)) {
                var base_idx = j - 1;
                if (base_idx > min_idx and isClusterPair(cells[base_idx - 1].char, cells[base_idx], cells[j])) {
                    base_idx -= 1;
                }
                return base_idx;
            }
            return j;
        }

        // Guard against runaway scan across multiple long words without vowels
        if (pos - j >= 5) {
            return j;
        }
    }
    return first_tai_idx;
}

/// Returns true if cp is Thai SARA AM (U+0E33) or Lao SARA AM (U+0EB3).
/// Both are precomposed vowels that visually project a NIKHAHIT mark onto
/// the preceding consonant cell (x - 1) during terminal font shaping.
pub fn isSaraAm(cp: u21) bool {
    return cp == 0x0E33 or cp == 0x0EB3;
}

/// True if (first, second) is a two-consonant onset cluster (bugs #621/#625/#628):
/// กร กล กว ขร ขล ขว คร คล คว ตร ดร ปร ปล พร พล ฟร ฟล ผร ผล บร บล ทร
/// and the ร-group ศร จร ซร สร as one class, plus Lao equivalents. An
/// explicit pair table — not "any obstruent + ร/ล/ว" — so ชรา/ตลาด keep
/// their syllable breaks, inherent-vowel clusters (ตรง) still merge, and
/// the forward/backward scans agree.
fn isOnsetCluster(first: u21, second: u21) bool {
    return switch (first) {
        0x0E01, 0x0E02, 0x0E03, 0x0E04 => second == 0x0E23 or second == 0x0E25 or second == 0x0E27, // ก ข ฃ ค + ร ล ว
        0x0E08, 0x0E0B, 0x0E15, 0x0E17, 0x0E28, 0x0E2A => second == 0x0E23, // จ ซ ต ท ศ ส + ร (one group, bugs #628/#631; ซ is 0x0E0B, not 0x0E0C ฌ)
        0x0E14 => second == 0x0E23, // ด + ร
        0x0E1A => second == 0x0E23 or second == 0x0E25, // บ + ร ล (บ+ร gated in isClusterPair, bug #631)
        0x0E1B, 0x0E1C, 0x0E1E, 0x0E1F => second == 0x0E23 or second == 0x0E25, // ป ผ พ ฟ + ร ล
        0x0E81, 0x0E82, 0x0E84 => second == 0x0EA3 or second == 0x0EA5 or second == 0x0EA7, // ກ ຂ ຄ + ຣ ລ ວ
        0x0E8A, 0x0E95, 0x0E97, 0x0EAA => second == 0x0EA3, // ຊ ຕ ທ ສ + ຣ
        0x0E9A => second == 0x0EA3 or second == 0x0EA5, // ບ + ຣ ລ (ບ+ຣ gated likewise)
        0x0E9B, 0x0E9C, 0x0E9E, 0x0E9F => second == 0x0EA3 or second == 0x0EA5, // ປ ຜ ພ ຟ + ຣ ລ
        else => false,
    };
}

/// Initials that can head a ัว-nucleus syllable (bugs #628/#631): any
/// base consonant EXCEPT sibilants — after a sibilant, ั written on the
/// next consonant belongs to the FIRST syllable (สวัสดี = สะ|วัด) and the
/// boundary must survive. Sonorant initials (มัว, ยั่ว, นัว) DO take ั+ว.
fn isUwaInitial(cp: u21) bool {
    return switch (cp) {
        0x0E0B,
        0x0E28,
        0x0E29,
        0x0E2A, // ซ ศ ษ ส
        0x0E8A,
        0x0EAA, // ຊ ສ
        => false,
        else => isThaiBase(cp),
    };
}

/// Cluster-pair test for both scanners (bugs #628/#631): a listed onset
/// cluster — with บ+ร / ບ+ຣ gated on a following vowel after ร (บรา
/// merges, บริษัท keeps its บอ|ริ break) — or the ัว vowel: ว carrying
/// SARA A (0x0E31 / Lao 0x0EB1) after a ัว-initial is a vowel carrier,
/// not a consonant, so ตัว/ปวด/มัว stay one cluster while สวัสดี splits.
fn isClusterPair(first: u21, second: Cell, after: ?Cell) bool {
    if (isOnsetCluster(first, second.char)) {
        const gated_bo_ro = (first == 0x0E1A and second.char == 0x0E23) or
            (first == 0x0E9A and second.char == 0x0EA3);
        if (!gated_bo_ro) return true;
        return if (after) |a| isThaiFollowingVowel(a.char) else false;
    }
    if (!isUwaInitial(first)) return false;
    if (second.char == 0x0E27) {
        if (char_width.combiningCodepoint(second.comb1) == 0x0E31) return true;
        if (char_width.combiningCodepoint(second.comb2) == 0x0E31) return true;
    }
    if (second.char == 0x0EA7) {
        if (char_width.combiningCodepoint(second.comb1) == 0x0EB1) return true;
        if (char_width.combiningCodepoint(second.comb2) == 0x0EB1) return true;
    }
    return false;
}

/// Find the end of a Thai or Lao visual cluster starting at position `start`.
///
/// A Tai (Thai or Lao) cluster in the grid has the form:
///   [leading vowel] + base + [following vowels] + [right-attaching marks]
///
/// Combining marks (tone marks, vowel signs) are stored in the comb1/comb2
/// fields of the base or following-vowel cell, not as separate cells.
///
/// Right-attaching marks (PAIYANNOI, MAI YAMOK, Lao ELLIPSIS, Lao KO LA) occupy their own cells
/// but are consumed into the cluster so they are never split from the
/// preceding syllable.
///
/// Returns the index after the last cell belonging to the cluster.
/// If the cell at `start` is not the start of a Thai or Lao cluster, returns
/// `start + 1`.
pub fn findThaiClusterEnd(line: []const Cell, start: usize) usize {
    if (start >= line.len) return start;

    const cp = line[start].char;
    if (!isThaiOrLao(cp)) return start + 1;

    var pos = start;

    // Step past an optional leading vowel
    if (isThaiLeadingVowel(cp)) {
        pos += 1;
        if (pos >= line.len) return start + 1;
    }

    // Current cell must be a base character. Right-attaching marks
    // are not valid cluster starts (they attach to a preceding base).
    const base_cp = line[pos].char;
    if (!isThaiBase(base_cp)) {
        return start + 1;
    }

    // Check for Ro Han (รร) following the base consonant (Thai only)
    if (pos + 2 < line.len and line[pos + 1].char == 0x0E23 and line[pos + 2].char == 0x0E23) {
        pos += 3;
    } else {
        // Advance past the base, then consume one optional second
        // consonant iff (base, second) is a listed onset cluster
        // (bugs #621/#625). Inherent-vowel clusters (ตรง) merge with no
        // vowel present; non-clusters (ชรา, ย+ว in เที่ยว, ส+ว in สวัสดี)
        // keep their syllable breaks for rewrap.
        pos += 1;
        if (pos < line.len and isClusterPair(base_cp, line[pos], if (pos + 1 < line.len) line[pos + 1] else null)) {
            pos += 1;
        }
    }
    if (pos >= line.len) return pos;

    // Check for optional following vowels (may have multiple, e.g. เ-าะ / ເ-າະ as in เกาะ / ເກາະ)
    while (pos < line.len and isThaiFollowingVowel(line[pos].char)) {
        pos += 1;
    }

    // Consume any trailing right-attaching marks
    while (pos < line.len and isThaiRightAttaching(line[pos].char)) {
        pos += 1;
    }

    return pos;
}

// ── Tests ──

test "isThai: within range" {
    try testing.expect(isThai(0x0E01)); // KO KAI
    try testing.expect(isThai(0x0E3F)); // BAHT
    try testing.expect(isThai(0x0E5B)); // KHOMUT
}

test "isThai: outside range" {
    try testing.expect(!isThai(0x0000));
    try testing.expect(!isThai(0x0DFF));
    try testing.expect(!isThai(0x0E80));
    try testing.expect(!isThai(0x10FF));
}

test "isLao and isThaiOrLao" {
    try testing.expect(isLao(0x0E81)); // Lao KO
    try testing.expect(isLao(0x0ED0)); // Lao digit 0
    try testing.expect(!isLao(0x0E01)); // Thai KO
    try testing.expect(!isLao(0x0F00)); // Tibetan

    try testing.expect(isThaiOrLao(0x0E01)); // Thai KO
    try testing.expect(isThaiOrLao(0x0E81)); // Lao KO
    try testing.expect(!isThaiOrLao('A'));
}

test "isThaiCombining: all marks" {
    try testing.expect(isThaiCombining(0x0E31));
    try testing.expect(isThaiCombining(0x0E34));
    try testing.expect(isThaiCombining(0x0E35));
    try testing.expect(isThaiCombining(0x0E36));
    try testing.expect(isThaiCombining(0x0E37));
    try testing.expect(isThaiCombining(0x0E38));
    try testing.expect(isThaiCombining(0x0E39));
    try testing.expect(isThaiCombining(0x0E3A));
    try testing.expect(isThaiCombining(0x0E47));
    try testing.expect(isThaiCombining(0x0E48));
    try testing.expect(isThaiCombining(0x0E49));
    try testing.expect(isThaiCombining(0x0E4A));
    try testing.expect(isThaiCombining(0x0E4B));
    try testing.expect(isThaiCombining(0x0E4C));
    try testing.expect(isThaiCombining(0x0E4D));
    try testing.expect(isThaiCombining(0x0E4E));
}

test "isThaiCombining: FONGMAN and SARA AM are not combining" {
    try testing.expect(!isThaiCombining(0x0E4F)); // FONGMAN  — Po, not Mn
    try testing.expect(!isThaiCombining(0x0E33)); // SARA AM — Lo, not Mn
}

test "isThaiLeadingVowel: all five" {
    try testing.expect(isThaiLeadingVowel(0x0E40));
    try testing.expect(isThaiLeadingVowel(0x0E41));
    try testing.expect(isThaiLeadingVowel(0x0E42));
    try testing.expect(isThaiLeadingVowel(0x0E43));
    try testing.expect(isThaiLeadingVowel(0x0E44));
    try testing.expect(!isThaiLeadingVowel(0x0E3F));
    try testing.expect(!isThaiLeadingVowel(0x0E45));
}

test "isThaiFollowingVowel: all five" {
    try testing.expect(isThaiFollowingVowel(0x0E30)); // SARA A
    try testing.expect(isThaiFollowingVowel(0x0E31)); // MAI HAN AKAT
    try testing.expect(isThaiFollowingVowel(0x0E32)); // SARA AA
    try testing.expect(isThaiFollowingVowel(0x0E33)); // SARA AM
    try testing.expect(isThaiFollowingVowel(0x0E45)); // LAKKHANGYAO
    try testing.expect(!isThaiFollowingVowel(0x0E01));
}

test "isThaiRightAttaching: PAIYANNOI and MAI YAMOK" {
    try testing.expect(isThaiRightAttaching(0x0E2F)); // PAIYANNOI
    try testing.expect(isThaiRightAttaching(0x0E46)); // MAI YAMOK
    try testing.expect(!isThaiRightAttaching(0x0E01)); // KO KAI
    try testing.expect(!isThaiRightAttaching(0x0E40)); // leading vowel
    try testing.expect(!isThaiRightAttaching(0x0E30)); // following vowel
}

test "isThaiBase: consonants, digits, punctuation" {
    try testing.expect(isThaiBase(0x0E01)); // KO KAI
    try testing.expect(isThaiBase(0x0E3F)); // BAHT
    try testing.expect(isThaiBase(0x0E4F)); // FONGMAN
    try testing.expect(isThaiBase(0x0E50)); // digit 0
    try testing.expect(isThaiBase(0x0E59)); // digit 9
    try testing.expect(isThaiBase(0x0E5A)); // ANG KHANKHU
    try testing.expect(isThaiBase(0x0E5B)); // KHOMUT
}

test "isThaiBase: not vowels, combining, or attaching" {
    try testing.expect(!isThaiBase(0x0E31)); // MAI HAN AKAT   (combining)
    try testing.expect(!isThaiBase(0x0E34)); // SARA I         (combining)
    try testing.expect(!isThaiBase(0x0E40)); // leading vowel
    try testing.expect(!isThaiBase(0x0E30)); // SARA A         (following vowel)
    try testing.expect(!isThaiBase(0x0E32)); // SARA AA        (following vowel)
    try testing.expect(!isThaiBase(0x0E33)); // SARA AM        (following vowel)
    try testing.expect(!isThaiBase(0x0E45)); // LAKKHANGYAO    (following vowel)
    try testing.expect(!isThaiBase(0x0E2F)); // PAIYANNOI      (right-attaching)
    try testing.expect(!isThaiBase(0x0E46)); // MAI YAMOK      (right-attaching)
}

test "isThaiBase: non-Thai chars are not base" {
    try testing.expect(!isThaiBase('A'));
    try testing.expect(!isThaiBase(0x4E00));
    try testing.expect(!isThaiBase(0x0301));
}

test "findThaiClusterEnd: non-Thai returns start+1" {
    const line = [_]Cell{Cell.withChar('A')};
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: empty line returns start" {
    const line = [_]Cell{};
    try testing.expectEqual(@as(usize, 0), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base only" {
    var line = [_]Cell{Cell.withChar(0x0E01)}; // KO KAI
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: leading vowel + base" {
    var line = [_]Cell{
        Cell.withChar(0x0E40), // SARA E
        Cell.withChar(0x0E01), // KO KAI
    };
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base + following vowel" {
    var line = [_]Cell{
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E32), // SARA AA
    };
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base + MAI HAN AKAT (as following vowel)" {
    var line = [_]Cell{
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E31), // MAI HAN AKAT
    };
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base + Ro Han (รร)" {
    var line = [_]Cell{
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E23), // RO RUA
        Cell.withChar(0x0E23), // RO RUA
    };
    try testing.expectEqual(@as(usize, 3), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: two-consonant onset clusters — bug #621" {
    // ปลา: PO PLA + SARA AA — the whole onset+vowel is one cluster.
    var line = [_]Cell{
        Cell.withChar(0x0E1B), // PO PLA
        Cell.withChar(0x0E25), // LO LING
        Cell.withChar(0x0E32), // SARA AA
    };
    try testing.expectEqual(@as(usize, 3), findThaiClusterEnd(&line, 0));

    // กรุง: KO KAI + RO RUA onset cluster; SARA U rides as a combining
    // mark on RO RUA (real grid layout), then NGO NGU is the coda.
    var line2 = [_]Cell{
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E23), // RO RUA
        Cell.withChar(0x0E07), // NGO NGU
    };
    line2[1].comb1 = char_width.combiningIndex(0x0E38); // SARA U on RO RUA
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line2, 0));

    // ปะลา: PO PLA + SARA A + LO LING + SARA AA — two syllables; the first
    // cluster must stop after the vowel, not swallow the next onset.
    var line3 = [_]Cell{
        Cell.withChar(0x0E1B), // PO PLA
        Cell.withChar(0x0E30), // SARA A
        Cell.withChar(0x0E25), // LO LING
        Cell.withChar(0x0E32), // SARA AA
    };
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line3, 0));
}

test "findThaiClusterEnd: inherent-vowel clusters merge, non-clusters do not — bug #625" {
    // ตรง: TO + RO + NGO — inherent vowel, still one onset cluster.
    var line = [_]Cell{
        Cell.withChar(0x0E15), // TO
        Cell.withChar(0x0E23), // RO RUA
        Cell.withChar(0x0E07), // NGO NGU
    };
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));

    // ชรา: CHO + RO is NOT a cluster initial pair — syllable break after ช.
    var line2 = [_]Cell{
        Cell.withChar(0x0E0A), // CHO CHAN
        Cell.withChar(0x0E23), // RO RUA
        Cell.withChar(0x0E32), // SARA AA
    };
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line2, 0));

    // Forward/backward agreement: สวัสดี syllable start for ว+ั must be 1
    // (not merged with ส), matching the forward cluster boundary.
    var line3 = [_]Cell{
        Cell.withChar(0x0E2A), // SO SUA
        Cell.withChar(0x0E27), // WO WAEN
        Cell.withChar(0x0E2A), // SO SUA
        Cell.withChar(0x0E14), // DO DEK
    };
    line3[1].comb1 = char_width.combiningIndex(0x0E31); // SARA A on WO WAEN
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line3, 0));
    try testing.expectEqual(@as(usize, 1), findThaiSyllableStart(&line3, 2, 0));
}

test "findThaiClusterEnd: pair-table completeness and the ัว case — bug #628" {
    // ผลัก: PHO + LO onset (ผ arm), MAI TAIKHU comb on LO, KO KAI coda.
    var line = [_]Cell{
        Cell.withChar(0x0E1C), // PHO PHUNG
        Cell.withChar(0x0E25), // LO LING
        Cell.withChar(0x0E01), // KO KAI
    };
    line[1].comb1 = char_width.combiningIndex(0x0E47);
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));

    // บล็อก: BO + LO cluster (บ arm), MAI TAIKHU comb, O, KO.
    var line2 = [_]Cell{
        Cell.withChar(0x0E1A), // BO BAI MAI
        Cell.withChar(0x0E25), // LO LING
        Cell.withChar(0x0E2D), // O ANG
        Cell.withChar(0x0E01), // KO KAI
    };
    line2[1].comb1 = char_width.combiningIndex(0x0E47);
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line2, 0));

    // ศรี: SO SALA + RO cluster (ศร group), SARA II comb on RO.
    var line3 = [_]Cell{
        Cell.withChar(0x0E28), // SO SALA
        Cell.withChar(0x0E23), // RO RUA
    };
    line3[1].comb1 = char_width.combiningIndex(0x0E35);
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line3, 0));

    // ตัว: TO + WO carrying SARA A — the ัว vowel, one cluster.
    var line4 = [_]Cell{
        Cell.withChar(0x0E15), // TO TAO
        Cell.withChar(0x0E27), // WO WAEN
    };
    line4[1].comb1 = char_width.combiningIndex(0x0E31);
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line4, 0));
    // Backward scan agrees: syllable start of ัว is the ต cell.
    try testing.expectEqual(@as(usize, 0), findThaiSyllableStart(&line4, 2, 0));

    // ตลาด: TO + LO is NOT a cluster — break stays after ต.
    var line5 = [_]Cell{
        Cell.withChar(0x0E15), // TO TAO
        Cell.withChar(0x0E25), // LO LING
        Cell.withChar(0x0E32), // SARA AA
        Cell.withChar(0x0E14), // DO DEK
    };
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line5, 0));
}

test "findThaiClusterEnd: ซ typo, บ+ร gate, ม/ย ัว initials — bug #631" {
    // ไซร้: SO SO (0x0E0B, not 0x0E0C ฌ) + RO cluster, MAI THO comb on RO.
    var line = [_]Cell{
        Cell.withChar(0x0E0B), // SO SO
        Cell.withChar(0x0E23), // RO RUA
    };
    line[1].comb1 = char_width.combiningIndex(0x0E49);
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));

    // บริษัท: BO + RO + SARA I (comb on RO) + SO SUA... — บ+ร gated OFF
    // (no following-vowel cell after ร), break after บ survives.
    var line2 = [_]Cell{
        Cell.withChar(0x0E1A), // BO BAI MAI
        Cell.withChar(0x0E23), // RO RUA
        Cell.withChar(0x0E29), // SO RUSI
        Cell.withChar(0x0E17), // THO THAN
    };
    line2[1].comb1 = char_width.combiningIndex(0x0E34); // SARA I on RO
    line2[2].comb1 = char_width.combiningIndex(0x0E31); // SARA A on SO RUSI
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line2, 0));

    // บรา: BO + RO + SARA AA (own cell) — gate passes, one cluster.
    var line3 = [_]Cell{
        Cell.withChar(0x0E1A), // BO BAI MAI
        Cell.withChar(0x0E23), // RO RUA
        Cell.withChar(0x0E32), // SARA AA
    };
    try testing.expectEqual(@as(usize, 3), findThaiClusterEnd(&line3, 0));

    // มัว / ยั่ว: sonorant-initial ั+ว syllables stay one cluster.
    var line4 = [_]Cell{
        Cell.withChar(0x0E21), // MO MA
        Cell.withChar(0x0E27), // WO WAEN
    };
    line4[1].comb1 = char_width.combiningIndex(0x0E31);
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line4, 0));

    var line5 = [_]Cell{
        Cell.withChar(0x0E22), // YO YAK
        Cell.withChar(0x0E27), // WO WAEN
    };
    line5[1].comb1 = char_width.combiningIndex(0x0E31);
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line5, 0));
}

test "findThaiClusterEnd: leading vowel + base + following vowel" {
    var line = [_]Cell{
        Cell.withChar(0x0E40), // SARA E
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E32), // SARA AA
    };
    try testing.expectEqual(@as(usize, 3), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: leading vowel + base + multiple following vowels (เ-าะ as in เกาะ)" {
    var line = [_]Cell{
        Cell.withChar(0x0E40), // SARA E
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E32), // SARA AA
        Cell.withChar(0x0E30), // SARA A
    };
    try testing.expectEqual(@as(usize, 4), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base + multiple following vowels with right-attaching marks (เกาะๆ)" {
    var line = [_]Cell{
        Cell.withChar(0x0E40), // SARA E
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E32), // SARA AA
        Cell.withChar(0x0E30), // SARA A
        Cell.withChar(0x0E46), // MAI YAMOK
    };
    try testing.expectEqual(@as(usize, 5), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: leading vowel at end of line" {
    var line = [_]Cell{Cell.withChar(0x0E40)}; // SARA E at end — no base follows
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: start at following vowel alone" {
    var line = [_]Cell{Cell.withChar(0x0E32)}; // SARA AA alone
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base with combining marks in comb fields" {
    // Combining marks are stored in comb1/comb2 of the base cell,
    // not as separate cells. The cluster extent is the same.
    var line = [_]Cell{
        Cell.withChar(0x0E01), // KO KAI
    };
    line[0].comb1 = char_width.combiningIndex(0x0E34); // SARA I
    line[0].comb2 = char_width.combiningIndex(0x0E48); // MAI EK
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: leading vowel + base + comb marks on base" {
    var line = [_]Cell{
        Cell.withChar(0x0E40), // SARA E
        Cell.withChar(0x0E01), // KO KAI
    };
    line[1].comb1 = char_width.combiningIndex(0x0E34); // SARA I
    line[1].comb2 = char_width.combiningIndex(0x0E48); // MAI EK
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: cluster does not cross non-Thai boundary" {
    var line = [_]Cell{
        Cell.withChar(0x0E40), // SARA E
        Cell.withChar('A'), // non-Thai — cluster ends here
    };
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: mid-line start skips leading chars correctly" {
    var line = [_]Cell{
        Cell.withChar('A'), // non-Thai
        Cell.withChar(0x0E40), // SARA E
        Cell.withChar(0x0E01), // KO KAI
    };
    try testing.expectEqual(@as(usize, 3), findThaiClusterEnd(&line, 1));
}

test "findThaiClusterEnd: LAKKHANGYAO alone" {
    // LAKKHANGYAO is a following vowel — it's not a cluster start by itself.
    var line = [_]Cell{Cell.withChar(0x0E45)};
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base + MAI YAMOK" {
    var line = [_]Cell{
        Cell.withChar(0x0E17), // THO THAHAN
        Cell.withChar(0x0E46), // MAI YAMOK
    };
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base + PAIYANNOI" {
    var line = [_]Cell{
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E2F), // PAIYANNOI
    };
    try testing.expectEqual(@as(usize, 2), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: leading vowel + base + MAI YAMOK" {
    var line = [_]Cell{
        Cell.withChar(0x0E40), // SARA E
        Cell.withChar(0x0E17), // THO THAHAN
        Cell.withChar(0x0E46), // MAI YAMOK
    };
    try testing.expectEqual(@as(usize, 3), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: base + following vowel + MAI YAMOK" {
    var line = [_]Cell{
        Cell.withChar(0x0E01), // KO KAI
        Cell.withChar(0x0E32), // SARA AA
        Cell.withChar(0x0E46), // MAI YAMOK
    };
    try testing.expectEqual(@as(usize, 3), findThaiClusterEnd(&line, 0));
}

test "findThaiClusterEnd: right-attaching mark at start returns start+1" {
    var line = [_]Cell{
        Cell.withChar(0x0E46), // MAI YAMOK at start — no base before it
        Cell.withChar(0x0E01), // KO KAI
    };
    try testing.expectEqual(@as(usize, 1), findThaiClusterEnd(&line, 0));
}

test "cellHasMaiHanAkat" {
    var c = Cell.empty();
    try testing.expect(!cellHasMaiHanAkat(c));
    c.char = 0x0E31;
    try testing.expect(cellHasMaiHanAkat(c));
    c.char = 'ส';
    try testing.expect(!cellHasMaiHanAkat(c));
    c.comb1 = char_width.combiningIndex(0x0E31);
    try testing.expect(cellHasMaiHanAkat(c));
    c.comb1 = 0;
    c.comb2 = char_width.combiningIndex(0x0E31);
    try testing.expect(cellHasMaiHanAkat(c));
}

test "cellHasThanthakhat and cellHasVowelMark" {
    var c = Cell.empty();
    try testing.expect(!cellHasThanthakhat(c));
    try testing.expect(!cellHasVowelMark(c));

    c.char = 0x0E4C; // THANTHAKHAT
    try testing.expect(cellHasThanthakhat(c));

    c = Cell.withChar(0x0E27); // ว
    c.comb1 = char_width.combiningIndex(0x0E4C);
    try testing.expect(cellHasThanthakhat(c));

    var v = Cell.withChar(0x0E2A); // ส
    v.comb1 = char_width.combiningIndex(0x0E35); // SARA II
    try testing.expect(cellHasVowelMark(v));
}

test "findThaiSyllableStart with Thanthakhat and clusters" {
    // Word: สัตว์ (สั=0, ต=1, ว์=2)
    var sat = [_]Cell{
        Cell.withChar(0x0E2A), // ส
        Cell.withChar(0x0E15), // ต
        Cell.withChar(0x0E27), // ว
    };
    sat[0].comb1 = char_width.combiningIndex(0x0E31); // ั
    sat[2].comb1 = char_width.combiningIndex(0x0E4C); // ์
    try testing.expectEqual(@as(usize, 0), findThaiSyllableStart(&sat, 2, 0));

    // Word: แพทย์ (แ=0, พ=1, ท=2, ย์=3)
    var phaet = [_]Cell{
        Cell.withChar(0x0E41), // แ
        Cell.withChar(0x0E1E), // พ
        Cell.withChar(0x0E17), // ท
        Cell.withChar(0x0E22), // ย
    };
    phaet[3].comb1 = char_width.combiningIndex(0x0E4C); // ์
    try testing.expectEqual(@as(usize, 0), findThaiSyllableStart(&phaet, 3, 0));

    // Compound phrase: มีสัตว์ (มี=0, สั=1, ต=2, ว์=3)
    var mee_sat = [_]Cell{
        Cell.withChar(0x0E21), // ม
        Cell.withChar(0x0E2A), // ส
        Cell.withChar(0x0E15), // ต
        Cell.withChar(0x0E27), // ว
    };
    mee_sat[0].comb1 = char_width.combiningIndex(0x0E35); // ี
    mee_sat[1].comb1 = char_width.combiningIndex(0x0E31); // ั
    mee_sat[3].comb1 = char_width.combiningIndex(0x0E4C); // ์
    try testing.expectEqual(@as(usize, 1), findThaiSyllableStart(&mee_sat, 3, 0));
}

test "Lao clusters and syllable start" {
    // Lao word: ເກາະ (ເ=0, ກ=1, າ=2, ະ=3) -> single compound cluster of length 4
    const koh = [_]Cell{
        Cell.withChar(0x0EC0), // ເ
        Cell.withChar(0x0E81), // ກ
        Cell.withChar(0x0EB2), // າ
        Cell.withChar(0x0EB0), // ະ
    };
    try testing.expectEqual(@as(usize, 4), findThaiClusterEnd(&koh, 0));

    // Lao Thanthakhat / Cancellation mark (◌໌ 0x0ECC)
    var c = Cell.withChar(0x0EA7); // Lao WO
    c.comb1 = char_width.combiningIndex(0x0ECC);
    try testing.expect(cellHasThanthakhat(c));

    // Lao Mai Kan (◌ັ 0x0EB1)
    var mk = Cell.withChar(0x0EA7); // Lao WO
    mk.comb1 = char_width.combiningIndex(0x0EB1);
    try testing.expect(cellHasMaiHanAkat(mk));
}

pub const ThBrk = opaque {};

pub const LibThai = struct {
    dynlib: std.DynLib,
    th_brk_new: *const fn (?[*]const u8) callconv(.c) ?*ThBrk,
    th_brk_delete: *const fn (?*ThBrk) callconv(.c) void,
    th_brk_wc_find_breaks: *const fn (?*ThBrk, [*]const u32, [*]c_int, usize) callconv(.c) c_int,
    brk: ?*ThBrk,
};

const InitState = enum(u8) {
    uninitialized = 0,
    initializing = 1,
    initialized = 2,
};

var libthai_instance: ?LibThai = null;
var libthai_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(InitState.uninitialized));

fn initLibThai() void {
    const paths = [_][]const u8{
        "/opt/homebrew/lib/libthai.dylib",
        "/usr/local/lib/libthai.dylib",
        "/usr/lib/libthai.dylib",
        "/usr/local/lib64/libthai.so.0",
        "/usr/local/lib64/libthai.so",
        "/usr/lib64/libthai.so.0",
        "/usr/lib64/libthai.so",
        "/usr/lib/libthai.so.0",
        "/usr/lib/libthai.so",
        "/usr/lib/x86_64-linux-gnu/libthai.so.0",
        "/usr/lib/x86_64-linux-gnu/libthai.so",
        "/usr/lib/aarch64-linux-gnu/libthai.so.0",
        "/usr/lib/aarch64-linux-gnu/libthai.so",
        "libthai.so.0",
        "libthai.so",
        "libthai.dylib",
    };
    for (paths) |path| {
        var dl = std.DynLib.open(path) catch continue;
        const th_brk_new = dl.lookup(*const fn (?[*]const u8) callconv(.c) ?*ThBrk, "th_brk_new") orelse {
            dl.close();
            continue;
        };
        const th_brk_delete = dl.lookup(*const fn (?*ThBrk) callconv(.c) void, "th_brk_delete") orelse {
            dl.close();
            continue;
        };
        const th_brk_wc_find_breaks = dl.lookup(*const fn (?*ThBrk, [*]const u32, [*]c_int, usize) callconv(.c) c_int, "th_brk_wc_find_breaks") orelse {
            dl.close();
            continue;
        };

        const brk = th_brk_new(null) orelse {
            dl.close();
            continue;
        };
        libthai_instance = LibThai{
            .dynlib = dl,
            .th_brk_new = th_brk_new,
            .th_brk_delete = th_brk_delete,
            .th_brk_wc_find_breaks = th_brk_wc_find_breaks,
            .brk = brk,
        };
        break;
    }
}

/// Returns a pointer to the globally initialized LibThai instance, or null if libthai is unavailable.
///
/// Thread safety:
/// Loading and initialization are synchronized using atomic state transitions (bug #504).
/// In accordance with szn's single-threaded event loop architecture (src/server/loop.zig),
/// terminal processing and reflow execute on the main server thread. If concurrent background
/// threads need to break words in the future, each thread should allocate its own ThBrk handle.
pub fn getLibThai() ?*const LibThai {
    while (true) {
        const state = libthai_state.load(.acquire);
        if (state == @intFromEnum(InitState.initialized)) {
            if (libthai_instance) |*inst| return inst;
            return null;
        }
        if (state == @intFromEnum(InitState.uninitialized)) {
            if (libthai_state.cmpxchgStrong(
                @intFromEnum(InitState.uninitialized),
                @intFromEnum(InitState.initializing),
                .acq_rel,
                .acquire,
            ) == null) {
                initLibThai();
                libthai_state.store(@intFromEnum(InitState.initialized), .release);
                if (libthai_instance) |*inst| return inst;
                return null;
            }
        }
        // Another thread is actively initializing; yield.
        std.Thread.yield() catch {};
    }
}

pub fn deinitLibThai() void {
    if (libthai_state.swap(@intFromEnum(InitState.uninitialized), .acq_rel) != @intFromEnum(InitState.uninitialized)) {
        if (libthai_instance) |*inst| {
            if (inst.brk) |b| inst.th_brk_delete(b);
            inst.dynlib.close();
            libthai_instance = null;
        }
    }
}

pub fn findWordBreaks(allocator: std.mem.Allocator, cells: []const Cell) ![]usize {
    return findWordBreaksWithScratch(allocator, allocator, cells);
}

/// Find Thai word break cell indices using `libthai`, allocating temporary
/// working buffers from `scratch_allocator` and the returned slice from
/// `result_allocator`.
///
/// Splits the input into contiguous Thai-containing spans (skipping non-Thai
/// stretches) and segments very long unbroken Thai spans in bounded overlapping
/// chunks so runtime stays strictly O(N) even on 64k+ unbroken Thai lines.
pub fn findWordBreaksWithScratch(
    result_allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    cells: []const Cell,
) ![]usize {
    const first_thai = blk: {
        for (cells, 0..) |c, idx| {
            if (isThai(c.char)) break :blk idx;
        }
        break :blk null;
    } orelse return result_allocator.alloc(usize, 0);

    const libthai = getLibThai() orelse return result_allocator.alloc(usize, 0);

    // Bounded window size keeps libthai's internal DP/backtracking strictly O(1)
    // per chunk (linear O(N) overall), while overlapping at verified word
    // boundaries >= CHUNK_OVERLAP codepoints before the window edge preserves
    // dictionary context (max Thai dictionary word length is well under 64).
    const CHUNK_LEN: usize = 2048;
    const CHUNK_OVERLAP: usize = 64;

    var codepoints: std.ArrayList(u32) = .empty;
    defer codepoints.deinit(scratch_allocator);
    var cell_indices: std.ArrayList(usize) = .empty;
    defer cell_indices.deinit(scratch_allocator);

    var chunk_buf: []u32 = &.{};
    defer if (chunk_buf.len > 0) scratch_allocator.free(chunk_buf);
    var breaks_buf: []c_int = &.{};
    defer if (breaks_buf.len > 0) scratch_allocator.free(breaks_buf);

    var result: std.ArrayList(usize) = .empty;
    errdefer result.deinit(result_allocator);

    var scan: usize = first_thai;
    while (scan < cells.len) {
        // Include 1 preceding context cell so libthai sees the non-Thai->Thai boundary.
        const span_start = scan -| 1;

        // Extend span across contiguous Thai cells and short gaps (<= 2 non-Thai cells)
        // so adjacent Thai words separated by spaces/punctuation stay in one span.
        var span_end = scan + 1;
        var non_thai_gap: usize = 0;
        var k = span_end;
        while (k < cells.len) : (k += 1) {
            if (isThai(cells[k].char)) {
                span_end = k + 1;
                non_thai_gap = 0;
            } else {
                non_thai_gap += 1;
                if (non_thai_gap > 2) break;
            }
        }
        // Include 1 trailing context cell for the Thai->non-Thai boundary.
        const ctx_end = @min(span_end + 1, cells.len);
        const span = cells[span_start..ctx_end];

        // Count exact UTF-32 codepoints in this span to avoid ArrayList growth churn.
        var cp_count: usize = 0;
        for (span) |c| {
            if (c.char != 0 and !c.is_padding) {
                cp_count += 1;
                if (c.comb1 != 0) cp_count += 1;
                if (c.comb2 != 0) cp_count += 1;
            }
        }

        if (cp_count > 0) {
            codepoints.clearRetainingCapacity();
            cell_indices.clearRetainingCapacity();
            if (codepoints.capacity < cp_count + 1) {
                try codepoints.ensureTotalCapacityPrecise(scratch_allocator, cp_count + 1);
            }
            if (cell_indices.capacity < cp_count) {
                try cell_indices.ensureTotalCapacityPrecise(scratch_allocator, cp_count);
            }

            for (span, 0..) |c, rel_i| {
                if (c.char != 0 and !c.is_padding) {
                    const abs_i = span_start + rel_i;
                    codepoints.appendAssumeCapacity(c.char);
                    cell_indices.appendAssumeCapacity(abs_i);
                    if (c.comb1 != 0) {
                        codepoints.appendAssumeCapacity(char_width.combiningCodepoint(c.comb1));
                        cell_indices.appendAssumeCapacity(abs_i);
                    }
                    if (c.comb2 != 0) {
                        codepoints.appendAssumeCapacity(char_width.combiningCodepoint(c.comb2));
                        cell_indices.appendAssumeCapacity(abs_i);
                    }
                }
            }

            const total_cps = codepoints.items.len;
            const work_len = @min(total_cps, CHUNK_LEN);
            if (breaks_buf.len < work_len) {
                if (breaks_buf.len > 0) scratch_allocator.free(breaks_buf);
                breaks_buf = try scratch_allocator.alloc(c_int, work_len);
            }

            if (total_cps <= CHUNK_LEN) {
                // Fast single-call path (covers all typical terminal lines verbatim).
                codepoints.appendAssumeCapacity(0);
                const num_breaks = libthai.th_brk_wc_find_breaks(
                    libthai.brk,
                    codepoints.items.ptr,
                    breaks_buf.ptr,
                    total_cps,
                );
                if (num_breaks > 0) {
                    const n_brk: usize = @intCast(num_breaks);
                    try result.ensureUnusedCapacity(result_allocator, n_brk);
                    for (breaks_buf[0..n_brk]) |raw| {
                        // A hostile/broken libthai must not panic on a negative position
                        // (bug #394); skip it like an out-of-range one.
                        if (raw < 0) continue;
                        const p: usize = @intCast(raw);
                        if (p < cell_indices.items.len) {
                            const cell_idx = cell_indices.items[p];
                            if (result.items.len == 0 or result.items[result.items.len - 1] < cell_idx) {
                                result.appendAssumeCapacity(cell_idx);
                            }
                        }
                    }
                }
            } else {
                // Bounded chunked path for huge unbroken Thai spans (> 2048 codepoints).
                if (chunk_buf.len < CHUNK_LEN + 1) {
                    if (chunk_buf.len > 0) scratch_allocator.free(chunk_buf);
                    chunk_buf = try scratch_allocator.alloc(u32, CHUNK_LEN + 1);
                }
                var pos: usize = 0;
                while (pos < total_cps) {
                    const end = @min(pos + CHUNK_LEN, total_cps);
                    const clen = end - pos;
                    @memcpy(chunk_buf[0..clen], codepoints.items[pos..end]);
                    chunk_buf[clen] = 0;

                    const num_breaks = libthai.th_brk_wc_find_breaks(
                        libthai.brk,
                        chunk_buf.ptr,
                        breaks_buf.ptr,
                        clen,
                    );
                    const n_brk: usize = if (num_breaks > 0) @intCast(num_breaks) else 0;

                    if (end == total_cps) {
                        if (n_brk > 0) {
                            try result.ensureUnusedCapacity(result_allocator, n_brk);
                            for (breaks_buf[0..n_brk]) |raw| {
                                if (raw < 0) continue;
                                const p: usize = @intCast(raw);
                                if (p < clen) {
                                    const cell_idx = cell_indices.items[pos + p];
                                    if (result.items.len == 0 or result.items[result.items.len - 1] < cell_idx) {
                                        result.appendAssumeCapacity(cell_idx);
                                    }
                                }
                            }
                        }
                        break;
                    }

                    // Pick the last word break with >= CHUNK_OVERLAP lookahead remaining.
                    const safe_max = clen -| CHUNK_OVERLAP;
                    var cut: usize = 0;
                    var emit_count: usize = 0;
                    for (breaks_buf[0..n_brk], 0..) |raw, bi| {
                        if (raw <= 0) continue;
                        const p: usize = @intCast(raw);
                        if (p <= safe_max) {
                            cut = p;
                            emit_count = bi + 1;
                        } else {
                            break;
                        }
                    }

                    if (cut > 0) {
                        try result.ensureUnusedCapacity(result_allocator, emit_count);
                        for (breaks_buf[0..emit_count]) |raw| {
                            if (raw < 0) continue;
                            const p: usize = @intCast(raw);
                            if (p < clen) {
                                const cell_idx = cell_indices.items[pos + p];
                                if (result.items.len == 0 or result.items[result.items.len - 1] < cell_idx) {
                                    result.appendAssumeCapacity(cell_idx);
                                }
                            }
                        }
                        pos += cut;
                    } else {
                        // No dictionary break within safe_max (e.g. long non-word
                        // repetition): do NOT emit tentative edge-zone breaks in
                        // (safe_max..clen); advance by safe_max so the trailing
                        // CHUNK_OVERLAP codepoints carry full dictionary context
                        // into the next chunk for any word straddling `end`.
                        pos += safe_max;
                    }
                }
            }
        }

        // Advance to the next Thai cell past ctx_end.
        scan = ctx_end;
        while (scan < cells.len and !isThai(cells[scan].char)) : (scan += 1) {}
    }

    return result.toOwnedSlice(result_allocator);
}

test "findWordBreaks using libthai if available" {
    if (getLibThai() == null) return;
    defer deinitLibThai();

    // "ภาษาไทย"
    var cells = [_]Cell{
        Cell.withChar(0x0E20), // ภ
        Cell.withChar(0x0E32), // า
        Cell.withChar(0x0E29), // ษ
        Cell.withChar(0x0E32), // า
        Cell.withChar(0x0E44), // ไ
        Cell.withChar(0x0E17), // ท
        Cell.withChar(0x0E22), // ย
    };

    const breaks = try findWordBreaks(testing.allocator, &cells);
    defer testing.allocator.free(breaks);

    // Should break into: ภาษา (end at index 4), ไทย (end at index 7)
    // libthai returns internal break positions, so it will return index 4.
    try testing.expect(breaks.len >= 1);
    try testing.expectEqual(@as(usize, 4), breaks[0]);
}

test "getLibThai: thread-safe concurrent access" {
    const Worker = struct {
        fn run() void {
            _ = getLibThai();
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{});
    }
    for (threads) |t| {
        t.join();
    }
}

test "isSaraAm: Thai and Lao SARA AM" {
    try testing.expect(isSaraAm(0x0E33)); // Thai SARA AM
    try testing.expect(isSaraAm(0x0EB3)); // Lao SARA AM
    try testing.expect(!isSaraAm(0x0E01)); // Thai KO KAI
    try testing.expect(!isSaraAm(0x0E32)); // Thai SARA AA
    try testing.expect(!isSaraAm('A'));
}

test "findWordBreaks handles >2048-codepoint Thai spans with strictly increasing breaks" {
    if (getLibThai() == null) return;
    defer deinitLibThai();

    // Repeat "ภาษาไทย" 450 times = 3,150 cells (> CHUNK_LEN = 2048).
    const word = [_]u21{ 0x0E20, 0x0E32, 0x0E29, 0x0E32, 0x0E44, 0x0E17, 0x0E22 };
    const total = word.len * 450;
    const cells = try testing.allocator.alloc(Cell, total);
    defer testing.allocator.free(cells);
    for (cells, 0..) |*c, idx| {
        c.* = Cell.withChar(word[idx % word.len]);
    }

    const breaks = try findWordBreaks(testing.allocator, cells);
    defer testing.allocator.free(breaks);

    try testing.expect(breaks.len > 400);
    var prev: usize = 0;
    for (breaks, 0..) |b, idx| {
        try testing.expect(b < total);
        if (idx > 0) try testing.expect(b > prev);
        prev = b;
    }
    try testing.expect(breaks[breaks.len - 1] > 2800);
}

test "findWordBreaks no-break chunk fallback preserves 64-cp overlap for straddling word" {
    if (getLibThai() == null) return;
    defer deinitLibThai();

    // 2045 repeated 'ก' (no internal word break in [0..1984]) immediately
    // followed by "ภาษาไทย" straddling the 2048-codepoint chunk boundary.
    const prefix_len: usize = 2045;
    const tail = [_]u21{ 0x0E20, 0x0E32, 0x0E29, 0x0E32, 0x0E44, 0x0E17, 0x0E22 }; // ภาษาไทย
    const cells = try testing.allocator.alloc(Cell, prefix_len + tail.len);
    defer testing.allocator.free(cells);
    for (0..prefix_len) |i| cells[i] = Cell.withChar(0x0E01);
    for (tail, 0..) |ch, i| cells[prefix_len + i] = Cell.withChar(ch);

    const breaks = try findWordBreaks(testing.allocator, cells);
    defer testing.allocator.free(breaks);

    // Must find the word boundary between "ภาษา" (4 cells) and "ไทย" at prefix_len + 4 (2049).
    var found_tail_break = false;
    for (breaks) |b| {
        if (b == prefix_len + 4) {
            found_tail_break = true;
            break;
        }
    }
    try testing.expect(found_tail_break);
}

test "findWordBreaks span splitting across gaps >= 3 matches whole-line libthai segmentation" {
    const libthai = getLibThai() orelse return;
    defer deinitLibThai();

    // Ambiguous Thai phrases separated by gaps of 1, 2, 3, and 6 non-Thai cells.
    // "ตากลม" ("ตา|กลม" / "ตาก|ลม") + gaps + "ภาษาไทย" + gap + "ตากลม".
    const text = [_]u21{
        0x0E15, 0x0E32, 0x0E01, 0x0E25, 0x0E21, // ตากลม
        ' ', // gap 1
        0x0E15, 0x0E32, 0x0E01, 0x0E25, 0x0E21, // ตากลม
        ' ', ' ', // gap 2
        0x0E20, 0x0E32, 0x0E29, 0x0E32, 0x0E44, 0x0E17, 0x0E22, // ภาษาไทย
        ' ', '-', ' ', // gap 3 (splits span)
        0x0E15, 0x0E32, 0x0E01, 0x0E25, 0x0E21, // ตากลม
        ' ', 'A', 'B', 'C', 'D', ' ', // gap 6 (splits span)
        0x0E20, 0x0E32, 0x0E29, 0x0E32, 0x0E44, 0x0E17, 0x0E22, // ภาษาไทย
    };
    var cells: [text.len]Cell = undefined;
    for (text, 0..) |ch, i| cells[i] = Cell.withChar(ch);

    const got = try findWordBreaks(testing.allocator, &cells);
    defer testing.allocator.free(got);

    // Reference: single whole-line th_brk_wc_find_breaks call.
    var wcs: [text.len + 1]u32 = undefined;
    for (text, 0..) |ch, i| wcs[i] = ch;
    wcs[text.len] = 0;
    var raw_breaks: [text.len]c_int = undefined;
    const n_raw = libthai.th_brk_wc_find_breaks(libthai.brk, &wcs, &raw_breaks, text.len);
    const n_brk: usize = if (n_raw > 0) @intCast(n_raw) else 0;

    // Every Thai-adjacent break in the whole-line call must appear identically in `got`.
    for (raw_breaks[0..n_brk]) |r| {
        if (r < 0) continue;
        const idx: usize = @intCast(r);
        if (idx == 0 or idx >= text.len) continue;
        const touches_thai = isThai(text[idx - 1]) or isThai(text[idx]);
        if (!touches_thai) continue;
        var found = false;
        for (got) |g| {
            if (g == idx) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}
