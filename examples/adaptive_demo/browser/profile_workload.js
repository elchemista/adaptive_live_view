export async function submitWorkload(page, { names, messages, waitForCommit }) {
  return page.evaluate(async ({ names, messages, waitForCommit }) => {
    const profile = document.getElementById("profile-value");
    const profileInput = document.getElementById("profile-input");
    const profileSave = document.getElementById("profile-save");
    const messageList = document.getElementById("message-list");
    const messageInput = document.getElementById("message-input");
    const messageSend = document.getElementById("message-send");
    const pending = document.getElementById("adaptive-pending");
    const status = document.getElementById("adaptive-status");
    const results = [];

    function observe(element, ready, description, initiate) {
      const start = performance.now();

      return new Promise((resolve, reject) => {
        const timeout = setTimeout(() => {
          observer.disconnect();
          reject(Error(`Timed out observing ${description}`));
        }, 12_000);
        const updated = () => {
          if (!ready()) return;
          observer.disconnect();
          clearTimeout(timeout);
          resolve(performance.now() - start);
        };
        const observer = new MutationObserver(updated);
        observer.observe(element, {
          attributes: true,
          subtree: true,
          characterData: true,
          childList: true
        });
        initiate();
      });
    }

    async function submit(kind, text) {
      const isProfile = kind === "profile";
      const input = isProfile ? profileInput : messageInput;
      const submit = isProfile ? profileSave : messageSend;
      const shown = isProfile
        ? () => profile.textContent.trim() === text
        : () => Array.from(messageList.children).some((item) => item.textContent.trim() === text);

      input.value = text;
      input.dispatchEvent(new Event("input", { bubbles: true }));
      const feedback = observe(isProfile ? profile : messageList, shown, kind, () => submit.click());

      // Start observing before the ACK can be applied, including when feedback comes in the same patch.
      const commit = waitForCommit
        ? observe(status, () => status.dataset.status === "confirmed" &&
            pending.textContent === "0" && shown(), `${kind} commit`, () => {})
        : null;

      try {
        const feedbackMs = await feedback;
        const canonicalMs = commit ? await commit : pending ? null : feedbackMs;
        results.push({ kind, feedbackMs, canonicalMs });
      } catch (error) {
        // The confirmation observer may finish timing out after the feedback observer.
        if (commit) await commit.catch(() => {});
        throw error;
      }
    }

    for (let index = 0; index < Math.max(names.length, messages.length); index += 1) {
      if (index < names.length) await submit("profile", names[index]);
      if (index < messages.length) await submit("message", messages[index]);
    }

    return results;
  }, { names, messages, waitForCommit });
}

export function summarizeFrames(frames) {
  const outbound = frames.filter(({ direction }) => direction === "sent");
  const inbound = frames.filter(({ direction }) => direction === "received");
  const bytes = (direction) => direction.reduce((sum, frame) => sum + frame.bytes, 0);

  return {
    outboundFrames: outbound.length,
    inboundFrames: inbound.length,
    outboundPayloadBytes: bytes(outbound),
    inboundPayloadBytes: bytes(inbound),
    eventPushes: outbound.filter(({ event }) => event === "event").length,
    syncRequests: outbound.filter(({ event, body }) => event === "event" && body.event === "adaptive:sync").length,
    budgetRequests: outbound.filter(({ event, body }) => event === "event" && body.event === "adaptive:budget").length,
    domDiffs: inbound.filter(({ event, body }) => {
      const diff = event === "diff" ? body : body?.response?.diff;
      return diff && Object.keys(diff).some((key) => key === "s" || key === "c" || /^\d+$/.test(key));
    }).length
  };
}

export function receivedMode(frames, mode) {
  return frames.some(({ direction, event, body }) => {
    const diff = event === "diff" ? body : body?.response?.diff;
    return direction === "received" && diff?.e?.some(([name, data]) =>
      name === "adaptive:capacity" && data.mode === mode);
  });
}
