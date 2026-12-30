using System.Text.Json;
using NAudio.Wave;
using Vosk;

namespace Fotokamera;

/// Hört dauerhaft auf „aufnehmen“, „Aufnahme“ und „Foto“. Läuft komplett auf dem PC, nichts geht ins Internet.
public sealed class Voice
{
    public event Action<string> Heard = _ => { };
    public event Action Shoot = () => { };

    readonly VoskRecognizer recognizer;

    public Voice()
    {
        Vosk.Vosk.SetLogLevel(-1);
        recognizer = new VoskRecognizer(new Model("models/vosk"), 16000); // relativer Pfad: Vosk scheitert an Umlauten im Ordnernamen
        recognizer.SetWords(true);
    }

    /// 16 kHz, 16 Bit, mono.
    public void Feed(byte[] samples, int count)
    {
        if (!recognizer.AcceptWaveform(samples, count)) return;
        using var json = JsonDocument.Parse(recognizer.Result());
        if (!json.RootElement.TryGetProperty("result", out var words)) return;
        // Unsicher Gehörtes ignorieren: lieber einmal wiederholen als falsch auslösen.
        var sure = words.EnumerateArray().Where(w => w.GetProperty("conf").GetDouble() > 0.8).Select(w => w.GetProperty("word").GetString()!).ToList();
        if (sure.Count == 0) return;
        Heard("Gehört: " + string.Join(" ", sure));
        if (sure.Any(w => w is "aufnehmen" or "aufnahme" or "foto")) Shoot();
    }

    public void Start()
    {
        try
        {
            var microphone = new WaveIn { WaveFormat = new WaveFormat(16000, 16, 1), BufferMilliseconds = 100 };
            microphone.DataAvailable += (_, e) => Feed(e.Buffer, e.BytesRecorded);
            microphone.RecordingStopped += (_, _) => { microphone.Dispose(); Retry(); }; // Mikrofon abgezogen oder gewechselt
            microphone.StartRecording();
            Heard("Sprache bereit: „Aufnehmen“ sagen");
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
