// GET /api/teams -> [{ id, name }] from start.gg, for the "I'm on a team" list.
// Cached, because every attendee can open it (unlike /api/roster, which always asks start.gg).
const { getRoster, isSavedCopy } = require('./_startgg');

module.exports = async function (req, res) {
  try {
    if (!process.env.EVENT_ID) throw new Error('EVENT_ID is not set');
    const roster = await getRoster();
    // data/roster.json can be from another event, so never offer those teams.
    if (isSavedCopy(roster)) throw new Error('start.gg could not be reached');
    const teams = Object.keys(roster).map(function (id) {
      return { id: id, name: roster[id].teamName };
    }).filter(function (t) { return t.name; }).sort(function (a, b) { return a.name.localeCompare(b.name); });
    res.setHeader('Cache-Control', 's-maxage=60, stale-while-revalidate=300');
    res.status(200).json(teams);
  } catch (error) {
    console.error(error);
    res.status(500).json({ error: error.message });
  }
};
