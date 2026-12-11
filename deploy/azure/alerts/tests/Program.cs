// Verifies deploy/azure/alerts/*.kql:
//  1. Microsoft's Kusto.Language parser/binder reports no errors (with and without the table).
//  2. KustoLoco (in-process KQL engine) executes the queries against scenario data with now()
//     pinned. KustoLoco is not Azure Monitor; it checks query logic, not service behaviour.
//     KustoLoco cannot execute a fuzzy union over a missing table, so the "table never created"
//     case is covered by the binder check in step 1 and the "no rows" scenarios in step 2.
// Usage: dotnet run --project deploy/azure/alerts/tests -- deploy/azure/alerts
using Kusto.Language;
using Kusto.Language.Symbols;
using KustoLoco.Core;

var alertsDir = args.Length > 0 ? args[0] : "deploy/azure/alerts";
var missedTemplate = File.ReadAllText(Path.Combine(alertsDir, "run-missed.kql"));
var failedQuery = File.ReadAllText(Path.Combine(alertsDir, "run-failed.kql"));

// Mirrors the main.bicep variables; defaults match the template parameter defaults.
static string Missed(string template, int day = 5, int hour = 6, int minute = 0,
    int timeoutSec = 3600, int retries = 1, int grace = 60, int window = 540)
{
    var offset = (day - 1) * 1440 + hour * 60 + minute;
    var deadline = (retries + 1) * timeoutSec / 60 + grace;
    return string.Format(template, offset, deadline, window);
}

var failures = 0;
void Check(string name, bool ok, string detail = "")
{
    Console.WriteLine($"{(ok ? "PASS" : "FAIL")}  {name}{(ok ? "" : "  " + detail)}");
    if (!ok) failures++;
}

// ---- static analysis with Kusto.Language --------------------------------------------
var table = new TableSymbol("ContainerAppConsoleLogs_CL", "(TimeGenerated: datetime, Log_s: string)");
var withTable = GlobalState.Default.WithDatabase(new DatabaseSymbol("ws", table));
var withoutTable = GlobalState.Default.WithDatabase(new DatabaseSymbol("ws"));
foreach (var (name, query) in new[] { ("run-missed", Missed(missedTemplate)), ("run-failed", failedQuery) })
{
    foreach (var (label, globals) in new[] { ("table exists", withTable), ("table missing", withoutTable) })
    {
        var errors = KustoCode.ParseAndAnalyze(query, globals).GetDiagnostics()
            .Where(d => d.Severity == DiagnosticSeverity.Error).Select(d => d.Message).ToList();
        Check($"{name} parses and binds ({label})", errors.Count == 0, string.Join("; ", errors));
    }
}

// ---- execution with KustoLoco ---------------------------------------------------------
static DateTime Utc(string s) =>
    DateTime.Parse(s, null, System.Globalization.DateTimeStyles.AdjustToUniversal | System.Globalization.DateTimeStyles.AssumeUniversal);
static Row Log(string ts, string evt) =>
    new(Utc(ts), $"{{\"timestamp\":\"{ts}\",\"level\":\"info\",\"event\":\"{evt}\",\"run_id\":\"r1\"}}");

async Task<long> Run(string query, string nowUtc, IEnumerable<Row> rows)
{
    var context = new KustoQueryContext();
    context.CopyDataIntoTable("ContainerAppConsoleLogs_CL", rows.ToArray());
    // KustoLoco converts a trailing-Z literal to machine local time; Kusto treats all
    // datetimes as UTC, so pin now() with an unqualified literal.
    var result = await context.RunQuery(query.Replace("now()", $"datetime({nowUtc.TrimEnd('Z')})"));
    if (!string.IsNullOrEmpty(result.Error)) throw new InvalidOperationException(result.Error);
    return result.RowCount;
}

async Task Expect(string name, string query, string now, IEnumerable<Row> rows, long expected)
{
    try
    {
        var n = await Run(query, now, rows);
        Check(name, n == expected, $"expected {expected} rows, got {n}");
    }
    catch (Exception e) { Check(name, false, e.Message); }
}

var missed = Missed(missedTemplate); // due 2027-01-05 06:00, deadline 09:00, fires until 18:00
var published = new[] { Log("2027-01-05T06:20:00Z", "outputs_published") };
var failedOnly = new[] { Log("2027-01-05T06:20:00Z", "step_failed") };
var lastMonth = new[] { Log("2026-12-05T06:20:00Z", "outputs_published") };
var empty = Array.Empty<Row>();

await Expect("missed: no run by deadline fires", missed, "2027-01-05T10:00:00Z", empty, 1);
await Expect("missed: successful publish suppresses", missed, "2027-01-05T10:00:00Z", published, 0);
await Expect("missed: failure events only still fires", missed, "2027-01-05T10:00:00Z", failedOnly, 1);
await Expect("missed: last month's success does not count", missed, "2027-01-05T10:00:00Z", lastMonth, 1);
await Expect("missed: before deadline is quiet", missed, "2027-01-05T08:59:00Z", empty, 0);
await Expect("missed: after alert window is quiet", missed, "2027-01-05T18:00:00Z", empty, 0);
await Expect("missed: before this month's schedule is quiet", missed, "2027-01-03T12:00:00Z", empty, 0);
await Expect("missed: job never logged anything fires", missed, "2027-01-05T17:59:00Z", empty, 1);

// Worst-case timings with a late-month schedule: the deadline falls in the next month.
var late = Missed(missedTemplate, day: 28, hour: 23, minute: 30, timeoutSec: 21600, retries: 3, grace: 360);
// due 2027-02-28 23:30, deadline +30 h = 2027-03-02 05:30
await Expect("missed: deadline in next month fires", late, "2027-03-02T06:00:00Z", empty, 1);
await Expect("missed: deadline in next month, success suppresses", late, "2027-03-02T06:00:00Z",
    new[] { Log("2027-03-01T10:00:00Z", "outputs_published") }, 0);

// Whatever the 6-hourly evaluation phase, a missed run fires at least once (at most twice;
// muteActionsDuration suppresses the duplicate notification).
var minFires = int.MaxValue;
var maxFires = 0;
for (var phase = 0; phase < 360; phase += 5)
{
    var fires = 0;
    for (var k = 0; k < 12; k++)
    {
        var t = Utc("2027-01-04T12:00:00Z").AddMinutes(phase + k * 360).ToString("yyyy-MM-ddTHH:mm:ssZ");
        fires += (int)await Run(missed, t, empty);
    }
    minFires = Math.Min(minFires, fires);
    maxFires = Math.Max(maxFires, fires);
}
Check("missed: every 6 h evaluation phase fires 1-2 times", minFires >= 1 && maxFires <= 2,
    $"min {minFires}, max {maxFires}");

var mixed = new[]
{
    Log("2027-01-05T06:10:00Z", "step_started"),
    Log("2027-01-05T06:11:00Z", "step_failed"),
    Log("2027-01-05T06:12:00Z", "container_run_failed"),
    Log("2027-01-05T06:13:00Z", "outputs_published"),
};
await Expect("failed: matches each failure event", failedQuery, "2027-01-05T07:00:00Z", mixed, 2);
await Expect("failed: success only is quiet", failedQuery, "2027-01-05T07:00:00Z", published, 0);
await Expect("failed: publish_failed matches", failedQuery, "2027-01-05T07:00:00Z",
    new[] { Log("2027-01-05T06:13:00Z", "publish_failed") }, 1);
await Expect("failed: no log rows is quiet", failedQuery, "2027-01-05T07:00:00Z", empty, 0);

Console.WriteLine(failures == 0 ? "All alert query checks passed." : $"{failures} check(s) failed.");
return failures == 0 ? 0 : 1;

public record Row(DateTime TimeGenerated, string Log_s);
