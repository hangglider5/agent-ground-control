import Foundation
import ImageIO
import Vision

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: ocr-privacy-scan.swift <image.png>\n".utf8))
    exit(64)
}

let imageURL = URL(fileURLWithPath: CommandLine.arguments[1])
guard
    let imageSource = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
    let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil)
else {
    FileHandle.standardError.write(Data("unable to decode image: \(imageURL.path)\n".utf8))
    exit(1)
}

let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = true
request.recognitionLanguages = ["en-US", "zh-Hans"]

do {
    let handler = VNImageRequestHandler(cgImage: image)
    try handler.perform([request])
} catch {
    FileHandle.standardError.write(Data("OCR failed: \(error)\n".utf8))
    exit(1)
}

let text = (request.results ?? [])
    .compactMap { $0.topCandidates(1).first?.string }
    .joined(separator: "\n")

if ProcessInfo.processInfo.environment["AGC_OCR_DEBUG"] == "1" {
    print(text)
}

let prohibitedPatterns: [(label: String, expression: String)] = [
    ("local user path", #"/Users/"#),
    ("private username or hostname", #"(?i)kenny(?:liang|'?s[- ]mac|s[- ]mac)"#),
    ("email address", #"(?i)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#),
    ("private key", #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
    ("authorization header", #"(?i)Authorization\s*:\s*(Bearer|Basic)"#),
    ("GitHub token", #"\bgh[pousr]_[A-Za-z0-9]{20,}\b"#),
    ("OpenAI-style secret", #"\bsk-[A-Za-z0-9_-]{20,}\b"#),
    ("unrelated FastGPT content", #"(?i)FastGPT|xinglin-fastgpt"#),
    ("unrelated messaging app", #"(?i)微信|WeChat|Feishu|Lark"#),
    ("unrelated system utility", #"(?i)Activity Monitor|All Processes"#),
    (
        "unrelated Codex chrome",
        #"(?i)\bOutputs\b|\bSubagents\b|Approve for me|\bSources\b\s*$|5\.6\s+(Sol|Terra)"#
    ),
]

var findings: [String] = []
for pattern in prohibitedPatterns {
    guard let regex = try? NSRegularExpression(pattern: pattern.expression) else { continue }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    if regex.firstMatch(in: text, range: range) != nil {
        findings.append(pattern.label)
    }
}

guard findings.isEmpty else {
    FileHandle.standardError.write(
        Data("privacy scan blocked capture: \(findings.joined(separator: ", "))\n".utf8)
    )
    exit(3)
}

print("privacy_scan=pass recognized_lines=\(text.split(separator: "\n").count)")
