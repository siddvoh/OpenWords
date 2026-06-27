import Foundation
import OpenWordsCore

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

private func testFnKeyStateMachine() {
    var startMachine = FnKeyStateMachine()
    expect(startMachine.update(isFnDown: true) == .startRecording, "Fn down should start recording")
    expect(startMachine.update(isFnDown: true) == nil, "Repeated Fn down should not restart recording")

    var stopMachine = FnKeyStateMachine()
    _ = stopMachine.update(isFnDown: true)
    expect(stopMachine.update(isFnDown: false) == .stopRecording, "Fn up should stop recording")
    expect(stopMachine.update(isFnDown: false) == nil, "Repeated Fn up should not stop twice")

    var idleMachine = FnKeyStateMachine()
    expect(idleMachine.update(isFnDown: false) == nil, "Fn up without prior down should do nothing")
}

private func testTranscriptParser() {
    expect(
        TranscriptParser.extractTranscript(from: #"{"text":"Hello from the microphone."}"#) == "Hello from the microphone.",
        "Parser should read JSON text output"
    )

    let verboseOutput = """
    Loading model...
    Transcribing /tmp/openwords.wav
    This is the dictated sentence.
    """
    expect(
        TranscriptParser.extractTranscript(from: verboseOutput) == "This is the dictated sentence.",
        "Parser should choose the last useful verbose line"
    )

    expect(
        TranscriptParser.extractTranscript(from: "[00:00.000 --> 00:01.000] Testing one two.") == "Testing one two.",
        "Parser should strip timestamp prefixes"
    )

    let verboseWhisperKitOutput = """
    Processing transcription result for: /tmp/last-recording.wav


    Transcription of last-recording.wav: 

    Hello, hi, how are you? Hello.
    """
    expect(
        TranscriptParser.extractTranscript(from: verboseWhisperKitOutput) == "Hello, hi, how are you? Hello.",
        "Parser should read verbose WhisperKit transcript output"
    )
}

private func testWhisperKitArguments() {
    let arguments = WhisperKitArguments.build(
        audioPath: "/tmp/sample.wav",
        model: "large-v3-v20240930_turbo_632MB",
        language: "en",
        prompt: nil
    )

    expect(arguments.contains("--language"), "Arguments should include language flag")
    expect(arguments.contains("en"), "Arguments should include English language code")
    expect(!arguments.contains("--prompt"), "Arguments should omit prompt unless explicitly configured")
    expect(arguments.contains("--verbose"), "Arguments should request verbose output because WhisperKit's default output can be blank")
}

private func testSmartFormatter() {
    expect(
        SmartFormatter.format("hello comma world full stop") == "Hello, world.",
        "Formatter should convert spoken punctuation"
    )

    expect(
        SmartFormatter.format("hello full stop um actually continue") == "Hello actually continue",
        "Formatter should remove punctuation when it is immediately followed by a filler"
    )

    expect(
        SmartFormatter.format("first line new line second line new paragraph done") == "First line\nSecond line\n\nDone",
        "Formatter should convert spoken line breaks"
    )

    expect(
        SmartFormatter.format("uh this is um fine exclamation mark") == "This is fine!",
        "Formatter should remove common filler words"
    )

    let enterCommand = SmartFormatter.formatWithActions("send this to claude press enter")
    expect(
        enterCommand.text == "Send this to claude",
        "Formatter should strip trailing press enter command"
    )
    expect(
        enterCommand.shouldPressEnter,
        "Formatter should request Enter for a trailing press enter command"
    )

    let middleEnter = SmartFormatter.formatWithActions("please press enter when ready")
    expect(
        middleEnter.text == "Please press enter when ready" && !middleEnter.shouldPressEnter,
        "Formatter should only treat press enter as a command at the end"
    )

    let replacements = TextReplacements.parse("""
    # source=target and TSV both work
    open words=OpenWords
    para heat\tParakeet
    """)
    expect(
        TextReplacements.apply(replacements, to: "open words uses para heat locally") == "OpenWords uses Parakeet locally",
        "Replacements should apply user vocabulary corrections case-insensitively"
    )

    expect(
        TextReplacements.apply(replacements, to: "open wordsmith should not change") == "open wordsmith should not change",
        "Replacements should not alter partial words"
    )
}

testFnKeyStateMachine()
testTranscriptParser()
testWhisperKitArguments()
testSmartFormatter()
print("All OpenWords core tests passed.")
