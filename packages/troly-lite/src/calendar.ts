export type CalendarInput = {
  title: string;
  date: string;
  start_time?: string;
  end_time?: string;
  location?: string;
  description?: string;
};

function compactUtc(value: Date) {
  return value.toISOString().replace(/[-:]/g, "").replace(/\.\d{3}Z$/, "Z");
}

function escapeIcs(value: string) {
  return value.replace(/\\/g, "\\\\").replace(/\n/g, "\\n").replace(/,/g, "\\,").replace(/;/g, "\\;");
}

function vietnamDate(date: string, time: string) {
  return new Date(`${date}T${time}:00+07:00`);
}

export function createCalendarLinks(input: CalendarInput) {
  const startTime = input.start_time ?? "09:00";
  const start = vietnamDate(input.date, startTime);
  const end = input.end_time ? vietnamDate(input.date, input.end_time) : new Date(start.getTime() + 60 * 60 * 1000);
  const dates = `${compactUtc(start)}/${compactUtc(end)}`;
  const query = new URLSearchParams({ action: "TEMPLATE", text: input.title, dates, ctz: "Asia/Ho_Chi_Minh" });
  if (input.location) query.set("location", input.location);
  if (input.description) query.set("details", input.description);
  const googleUrl = `https://calendar.google.com/calendar/render?${query.toString()}`;
  const uid = `${crypto.randomUUID()}@atum.app`;
  const ics = [
    "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Atum//Tro Ly Lite//VI", "CALSCALE:GREGORIAN",
    "BEGIN:VEVENT", `UID:${uid}`, `DTSTAMP:${compactUtc(new Date())}`, `DTSTART:${compactUtc(start)}`,
    `DTEND:${compactUtc(end)}`, `SUMMARY:${escapeIcs(input.title)}`,
    ...(input.location ? [`LOCATION:${escapeIcs(input.location)}`] : []),
    ...(input.description ? [`DESCRIPTION:${escapeIcs(input.description)}`] : []),
    "END:VEVENT", "END:VCALENDAR", "",
  ].join("\r\n");
  const icsUrl = `data:text/calendar;charset=utf-8,${encodeURIComponent(ics)}`;
  return { googleUrl, icsUrl, startTime, endTime: input.end_time ?? new Date(end.getTime()).toLocaleTimeString("en-GB", { timeZone: "Asia/Ho_Chi_Minh", hour: "2-digit", minute: "2-digit" }) };
}
