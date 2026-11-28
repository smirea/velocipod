export const FEEDBACK_ROUTE = "POST /api/feedback";

const REPO = "smirea/velocipod";
const LABELS = ["feedback"];
const BODY_LIMIT = 65_000;

type Report = {
  environment: { name: string; value: string }[];
  items: { number: number; text: string; title: string; code?: string }[];
};

export const feedbackAnswer = (status: number, body: { url: string } | { message: string }) =>
  Response.json(body, { status });

async function github(
  token: string,
  method: string,
  url: string,
  body?: BodyInit,
  type = "application/json",
) {
  const response = await fetch(url, {
    method,
    body,
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: "application/vnd.github+json",
      "User-Agent": "velocipod-feedback",
      ...(body ? { "Content-Type": type } : {}),
    },
  });
  if (!response.ok) {
    const text = (await response.text()).slice(0, 300);
    throw new Error(
      `GitHub answered ${response.status} to ${method} ${new URL(url).pathname}: ${text}`,
    );
  }
  return (await response.json()) as Record<string, unknown>;
}

function fenced(text: string, language = "") {
  const longest = Math.max(0, ...(text.match(/`+/g) ?? []).map((run) => run.length));
  const fence = "`".repeat(Math.max(3, longest + 1));
  return `${fence}${language}\n${text}\n${fence}`;
}

const quoted = (text: string) =>
  text
    .split(/\r?\n/)
    .map((line) => `> ${line}`)
    .join("\n");

const collapsed = (summary: string, text: string) =>
  `<details>\n<summary>${summary}</summary>\n\n${fenced(text, "json")}\n\n</details>`;

function issueBody(id: string, title: string, image: string, report: Report) {
  const items = report.items.map(
    (item) =>
      `**${item.number}. ${item.title}**${item.code ? ` · \`${item.code}\`` : ""}\n\n${quoted(item.text)}`,
  );
  const environment = report.environment
    .map((entry) => `${entry.name}: ${entry.value}`)
    .join(" · ");
  return [`![${title}](${image})`, ...items, environment, `<!-- feedback post ${id} -->`]
    .filter(Boolean)
    .join("\n\n");
}

const CUT = "\n\n…cut here. `feedback.json` in the comments has every item in full.";
const bounded = (body: string) =>
  body.length <= BODY_LIMIT ? body : body.slice(0, BODY_LIMIT - CUT.length) + CUT;

export async function fileFeedbackIssue(request: Request, token: string): Promise<Response> {
  const form = await request.formData().catch(() => undefined);
  const [id, title, image, file] = ["id", "title", "image", "report"].map((name) =>
    form?.get(name),
  );
  if (
    typeof id !== "string" ||
    typeof title !== "string" ||
    !(image instanceof File) ||
    !(file instanceof File)
  ) {
    return feedbackAnswer(400, {
      message: "Send multipart/form-data with id, title, image, and report.",
    });
  }
  try {
    const json = await file.text();
    const report = JSON.parse(json) as Report;
    const api = `https://api.github.com/repos/${REPO}`;
    const repository = await github(token, "GET", api);
    const upload = new URL("https://uploads.github.com/user-attachments/assets");
    upload.search = String(
      new URLSearchParams({
        name: "feedback.png",
        content_type: "image/png",
        repository_id: String(repository.id),
      }),
    );
    const asset = await github(
      token,
      "POST",
      upload.href,
      await image.arrayBuffer(),
      "application/octet-stream",
    );

    const body = issueBody(id, title, asset.url as string, report);
    const whole = `${body}\n\n${collapsed("feedback.json", json)}`;
    const issue = await github(
      token,
      "POST",
      `${api}/issues`,
      JSON.stringify({
        title,
        body: whole.length <= BODY_LIMIT ? whole : bounded(body),
        labels: LABELS,
      }),
    );
    if (whole.length > BODY_LIMIT) {
      const size = BODY_LIMIT - 1000;
      const parts = Math.ceil(json.length / size);
      for (let part = 0; part < parts; part++) {
        const comment = collapsed(
          `feedback.json, part ${part + 1} of ${parts}`,
          json.slice(part * size, (part + 1) * size),
        );
        await github(
          token,
          "POST",
          `${api}/issues/${issue.number}/comments`,
          JSON.stringify({ body: comment }),
        );
      }
    }
    return feedbackAnswer(201, { url: issue.html_url as string });
  } catch (error) {
    return feedbackAnswer(502, { message: (error as Error).message });
  }
}
