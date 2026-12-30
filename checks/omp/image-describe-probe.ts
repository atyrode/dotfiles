// Diagnostic, not a registered check: a made-up text-only model that answers with the text it received, so that a run
// with an attached image shows what OMP's vision role described.
//   omp -p --model image-probe/text -e checks/omp/image-describe-probe.ts @image.png "What is in this picture?"
import { AssistantMessageEventStream, type AssistantMessage } from "@oh-my-pi/pi-ai";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

export default function imageDescribeProbe(pi: ExtensionAPI): void {
  pi.registerProvider("image-probe", {
    baseUrl: "fixture://image-probe",
    apiKey: "public-fixture-key",
    api: "image-probe-script",
    models: [{
      id: "text",
      name: "Text-only probe",
      reasoning: false,
      input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 200000,
      maxTokens: 4096,
    }],
    streamSimple(model, context) {
      const received = context.messages.filter(message => message.role === "user").map(message => message.content);
      const stream = new AssistantMessageEventStream();
      queueMicrotask(() => {
        const message: AssistantMessage = {
          role: "assistant",
          content: [{ type: "text", text: `RECEIVED ${JSON.stringify(received).slice(-3000)}` }],
          api: model.api,
          provider: model.provider,
          model: model.id,
          usage: {
            input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
          },
          stopReason: "stop",
          timestamp: Date.now(),
        };
        stream.push({ type: "start", partial: message });
        stream.push({ type: "done", reason: "stop", message });
      });
      return stream;
    },
  });
}
