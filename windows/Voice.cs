using System.Text.Json;
using NAudio.Wave;
using Vosk;

namespace WebcamScanner;

public enum Command { Capture, NewDocument, DeleteLast }

/// Hört dauerhaft auf wenige feste Befehle. Läuft komplett auf dem PC, unabhängig von Windows-Sprachpaketen.
public sealed class Voice
{
    public event Action<string> Heard = _ => { };
    public event Action<Command> Spoken = _ => { };

    static readonly (string Phrase, Command Command)[] Phrases =
    [
        ("aufnehmen", Command.Capture), ("aufnahme", Command.Capture), ("foto", Command.Capture),
        ("neues dokument", Command.NewDocument), ("seite löschen", Command.DeleteLast),
    ];
    // [unk] fängt alles andere auf, damit normales Reden keinen Befehl auslöst.
    const string Grammar = """["aufnehmen", "aufnahme", "ein foto", "neues dokument", "letzte seite löschen", "[unk]"]""";

    /// Der zuerst gesagte Befehl gewinnt, damit „Aufnehmen … neues Dokument“ nie die Seite verschluckt.
    public static Command? Parse(string text) => Phrases
        .Select(p => (At: text.ToLowerInvariant().IndexOf(p.Phrase, StringComparison.Ordinal), p.Command))
        .Where(p => p.At >= 0).OrderBy(p => p.At).Select(p => (Command?)p.Command).FirstOrDefault();

    readonly VoskRecognizer recognizer;

    public Voice()
    {
        Vosk.Vosk.SetLogLevel(-1);
        recognizer = new VoskRecognizer(new Model("models/vosk"), 16000, Grammar);
        recognizer.SetWords(true);
    }

    /// 16 kHz, 16 Bit, mono.
    public void Feed(byte[] samples, int count)
    {
        if (!recognizer.AcceptWaveform(samples, count)) return;
        using var json = JsonDocument.Parse(recognizer.Result());
        if (!json.RootElement.TryGetProperty("result", out var words)) return;
        // Unsicher Gehörtes ignorieren: lieber einmal wiederholen als falsch auslösen.
        string text = string.Join(" ", words.EnumerateArray()
            .Where(w => w.GetProperty("conf").GetDouble() > 0.8).Select(w => w.GetProperty("word").GetString()).Where(w => w != "[unk]"));
        if (text == "") return;
        Heard("Gehört: " + text);
        if (Parse(text) is { } command) Spoken(command);
    }

    public void Start()
    {
        try
        {
            var microphone = new WaveIn { WaveFormat = new WaveFormat(16000, 16, 1), BufferMilliseconds = 100 };
            microphone.DataAvailable += (_, e) => Feed(e.Buffer, e.BytesRecorded);
            microphone.RecordingStopped += (_, _) => { microphone.Dispose(); Retry(); }; // Mikrofon abgezogen oder gewechselt
            microphone.StartRecording();
            Heard("Sprache bereit");
        }
        catch (Exception e)
        {
            Heard("Sprache aus, kein Mikrofon: " + e.Message);
            Retry();
        }
    }

    async void Retry()
    {
        await Task.Delay(3000);
        Start();
    }
}
