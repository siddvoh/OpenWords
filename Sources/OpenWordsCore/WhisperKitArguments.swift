public enum WhisperKitArguments {
    public static func build(
        audioPath: String,
        model: String,
        language: String?,
        prompt: String?
    ) -> [String] {
        var arguments = [
            "transcribe",
            "--audio-path", audioPath,
            "--model", model,
            "--verbose"
        ]

        if let language, !language.isEmpty {
            arguments.append(contentsOf: ["--language", language])
        }

        if let prompt, !prompt.isEmpty {
            arguments.append(contentsOf: ["--prompt", prompt])
        }

        return arguments
    }
}
