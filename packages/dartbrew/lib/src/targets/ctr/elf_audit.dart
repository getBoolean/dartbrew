import 'dart:convert';

/// ARMv7+ mnemonics the ARM11 (ARMv6K) cannot execute or that CTR objects
/// must never emit.
const ctrBannedMnemonics = <String>[
  'sdiv',
  'udiv',
  'movw',
  'movt',
  'dmb',
  'dsb',
  'isb',
  'ubfx',
  'sbfx',
  'bfi',
  'bfc',
  'rbit',
];

const _softMathAllowedVfp = <String>['vmov', 'vldr', 'vstr', 'vpush', 'vpop'];
final _highVfpOrNeonRegister = RegExp(r'\b(?:d(?:1[6-9]|2[0-9]|3[01])|q\d+)\b');
final _armMappingSymbol = RegExp(r'^\$[adtx](?:\.|$)');
final _fileHeaderLine = RegExp(r'^File:\s+', multiLine: true);
final _elfHeaderLine = RegExp(r'^ELF Header:', multiLine: true);
final _cpuArchLine = RegExp(r'Tag_CPU_arch:\s*(\S+)');
final _fpArchLine = RegExp(r'Tag_FP_arch:\s*([^\r\n]+)');
final _simdArchLine = RegExp(r'Tag_Advanced_SIMD_arch:\s*([^\r\n]+)');
final _vfpArgsLine = RegExp(r'Tag_ABI_VFP_args:\s*([^\r\n]+)');

/// ARM EABI `Tag_CPU_arch` values executable on ARM11 MPCore (ARMv6K).
const _allowedArmCpuArches = <String>{
  'Pre-v4',
  'v4',
  'v4T',
  'v5',
  'v5T',
  'v5TE',
  'v5TEJ',
  'v6',
  'v6K',
  'v6KZ',
};

/// ARM EABI `Tag_FP_arch` values supported by ARM11 VFP11 (VFPv2).
const _allowedArmFpArches = <String>{'VFPv1', 'VFPv2'};

List<String> _splitElfMembers(String output, RegExp boundary) {
  final matches = boundary.allMatches(output).toList();
  if (matches.isEmpty) {
    final trimmed = output.trim();
    return trimmed.isEmpty ? const [] : [trimmed];
  }
  final blocks = <String>[];
  for (var i = 0; i < matches.length; i++) {
    final start = matches[i].start;
    final end = i + 1 < matches.length ? matches[i + 1].start : output.length;
    blocks.add(output.substring(start, end));
  }
  return blocks;
}

/// Parses `nm -g --defined-only --format=posix` output into defined global
/// symbol names, omitting ARM mapping symbols (`$a`, `$d`, `$t`).
Set<String> parseDefinedElfSymbols(String listing) {
  final result = <String>{};
  for (final match in RegExp(
    r'^(\S+)[ \t]+([A-Za-z])[ \t]+[0-9a-fA-F]+\b',
    multiLine: true,
  ).allMatches(listing)) {
    final name = match[1]!;
    final kind = match[2]!;
    if (kind == 'U' || kind == 'u' || _armMappingSymbol.hasMatch(name)) {
      continue;
    }
    result.add(name);
  }
  return result;
}

/// Parses `nm -u` output into undefined symbol names, omitting ARM mapping
/// symbols.
Set<String> parseUndefinedElfSymbols(String listing) {
  final result = <String>{};
  for (final line in const LineSplitter().convert(listing)) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    final parts = trimmed.split(RegExp(r'\s+'));
    if (parts.length < 2) continue;
    final kind = parts[parts.length - 2];
    if (kind != 'U' && kind != 'w') continue;
    final name = parts.last;
    if (_armMappingSymbol.hasMatch(name)) continue;
    result.add(name);
  }
  return result;
}

/// Audits a compiled ELF object, static archive, or shared library for CTR
/// ARMv6K hard-float compatibility.
///
/// Validates every member (including every `.o` inside a `.a` archive) for
/// little-endian ELF32 ARM headers, ARMv6K-or-older `Tag_CPU_arch` / VFPv2
/// `Tag_FP_arch` / absence of NEON `Tag_Advanced_SIMD_arch`, hard-float ABI,
/// absence of banned ARMv7 instructions and high VFP/NEON registers
/// (`d16`–`d31`, `q0`–`q15`), and (when [isSharedLibrary] is true) a single
/// `ET_DYN` ELF without Linux/glibc `DT_NEEDED` dependencies.
Future<void> auditCtrElf(
  String path, {
  required Future<String> Function(String toolName, List<String> arguments) run,
  bool allowVfpArithmetic = true,
  bool isSharedLibrary = false,
  bool requireInstructions = false,
  String label = 'CTR object',
}) async {
  final header = await run('readelf', ['-h', path]);
  final isArchive = _fileHeaderLine.hasMatch(header);
  final headerBlocks = isArchive
      ? _splitElfMembers(header, _fileHeaderLine)
      : _splitElfMembers(header, _elfHeaderLine);
  if (headerBlocks.isEmpty) {
    throw FormatException(
      '$label ($path) is not a little-endian ELF32 ARM binary.',
    );
  }
  if (isSharedLibrary && (isArchive || headerBlocks.length != 1)) {
    throw FormatException(
      '$label ($path) must be a single ET_DYN shared library, not an archive '
      'or multi-ELF file.',
    );
  }
  for (final block in headerBlocks) {
    if (_elfHeaderLine.allMatches(block).length > 1 ||
        !block.contains('ELF32') ||
        !block.contains('little endian') ||
        !RegExp(r'Machine:\s+ARM\s*$', multiLine: true).hasMatch(block)) {
      throw FormatException(
        '$label ($path) is not a little-endian ELF32 ARM binary.',
      );
    }
    if (isSharedLibrary) {
      if (!RegExp(r'Type:\s+DYN\b', multiLine: true).hasMatch(block)) {
        throw FormatException(
          '$label ($path) is not an ET_DYN shared library.',
        );
      }
      if (!block.contains('hard-float ABI')) {
        throw FormatException(
          '$label ($path) lacks the CTR hard-float EABI header flag.',
        );
      }
    }
  }
  if (isSharedLibrary) {
    final dynamicInfo = await run('readelf', ['-d', path]);
    for (final match in RegExp(
      r'\(NEEDED\)\s+Shared library:\s+\[([^\]]+)\]',
    ).allMatches(dynamicInfo)) {
      final dep = match[1]!;
      throw FormatException(
        '$label ($path) declares unsupported DT_NEEDED shared library '
        'dependency "$dep" (CTR shared libraries resolve imports from the '
        'application export table).',
      );
    }
  }

  final attributes = await run('readelf', ['-A', path]);
  final attrBlocks = isArchive || _fileHeaderLine.hasMatch(attributes)
      ? _splitElfMembers(attributes, _fileHeaderLine)
      : [attributes];
  if (isArchive && attrBlocks.length != headerBlocks.length) {
    throw FormatException(
      '$label ($path) archive member count mismatch between ELF headers '
      '(${headerBlocks.length}) and ARM attributes (${attrBlocks.length}).',
    );
  }
  for (final block in attrBlocks) {
    final cpuArches = _cpuArchLine.allMatches(block).toList();
    if (cpuArches.isEmpty) {
      throw FormatException(
        '$label ($path) lacks ARM EABI Tag_CPU_arch attributes.',
      );
    }
    for (final match in cpuArches) {
      final arch = match[1]!;
      if (!_allowedArmCpuArches.contains(arch)) {
        throw FormatException(
          '$label ($path) targets unsupported ARM CPU architecture "$arch" '
          '(CTR ARM11 requires ARMv6K or older).',
        );
      }
    }
    for (final match in _fpArchLine.allMatches(block)) {
      final fp = match[1]!.trim();
      if (!_allowedArmFpArches.contains(fp)) {
        throw FormatException(
          '$label ($path) targets unsupported ARM FPU architecture "$fp" '
          '(CTR ARM11 supports VFPv2 only).',
        );
      }
    }
    final simd = _simdArchLine.firstMatch(block);
    if (simd != null) {
      throw FormatException(
        '$label ($path) targets unsupported NEON/SIMD architecture '
        '"${simd[1]!.trim()}" (CTR ARM11 has no NEON).',
      );
    }
    if (!isSharedLibrary) {
      if (!block.contains('Tag_ABI_VFP_args: VFP registers')) {
        throw FormatException(
          '$label ($path) lacks the CTR hard-float ELF interface.',
        );
      }
    } else {
      final vfpArgs = _vfpArgsLine.firstMatch(block);
      if (vfpArgs != null && vfpArgs[1]!.trim() != 'VFP registers') {
        throw FormatException(
          '$label ($path) declares non-hard-float ABI "${vfpArgs[1]!.trim()}".',
        );
      }
    }
  }

  auditCtrDisassembly(
    await run('objdump', ['-d', path]),
    allowVfpArithmetic: allowVfpArithmetic,
    requireInstructions: requireInstructions,
    label: label,
  );
}

/// Validates objdump disassembly output against ARMv6K hardware limits.
void auditCtrDisassembly(
  String disassembly, {
  bool allowVfpArithmetic = true,
  bool requireInstructions = false,
  String label = 'CTR object',
}) {
  final instructions = RegExp(
    r'^[ \t]*[0-9a-f]+:[ \t]+(?:[0-9a-f]{8}|[0-9a-f]{4}(?: [0-9a-f]{4})?)[ \t]+(\S+)([^\r\n]*)',
    multiLine: true,
  ).allMatches(disassembly);
  if (requireInstructions && instructions.isEmpty) {
    throw FormatException('No instructions in $label disassembly.');
  }
  for (final instruction in instructions) {
    final op = instruction[1]!;
    final operands = instruction[2]!;
    if (ctrBannedMnemonics.any(op.startsWith)) {
      throw FormatException('Unsupported $label instruction: $op$operands');
    }
    if (op.startsWith('v')) {
      if (_highVfpOrNeonRegister.hasMatch(operands)) {
        throw FormatException(
          'Unsupported $label VFP/NEON register: $op$operands',
        );
      }
      if (!allowVfpArithmetic && !_softMathAllowedVfp.any(op.startsWith)) {
        throw FormatException('Unsupported $label instruction: $op$operands');
      }
    }
  }
}
