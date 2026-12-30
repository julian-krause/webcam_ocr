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
    }

    int fired; // schon ausgelöst im laufenden Satz

    /// 16 kHz, 16 Bit, mono. Löst aus, sobald das Wort erkannt ist, statt die Pause nach dem Satz abzuwarten (spart über eine Sekunde).
    /// shortcut: Zwischenergebnisse haben keine Sicherheit, lieber ein Foto zu viel; bei zu vielen Fehlauslösungen auf das Endergebnis warten.
    public void Feed(byte[] samples, int count)
    {
        bool end = recognizer.AcceptWaveform(samples, count);
        using var json = JsonDocument.Parse(end ? recognizer.Result() : recognizer.PartialResult());
        string text = json.RootElement.TryGetProperty(end ? "text" : "partial", out var t) ? t.GetString() ?? "" : "";
        for (int n = text.Split(' ').Count(w => w is "aufnehmen" or "aufnahme" or "foto"); fired < n; fired++) Shoot();
        if (!end) return;
        fired = 0;
        if (text != "") Heard("Gehört: " + text);
    }

    public void Start()
    {
        try
        {
            var microphone = new WaveIn { WaveFormat = new WaveFormat(16000, 16, 1), BufferMilliseconds = 50 };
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
