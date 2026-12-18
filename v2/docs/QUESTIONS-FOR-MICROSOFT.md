# Questions for Microsoft (Andrew, Wael, Matt)

Each question comes from something I could not settle in Microsoft's docs or labs. None of them is a complaint about the product. They decide whether a requirement can be met with the gateway alone.

1. **Model-call hooks.** The management API schema accepts `preModelCall` and `postModelCall` hooks (Learn, `aliases`). Lab 30 and the hooks docs only describe MCP tool calls. Do model-call hooks run today? What do they receive: the full prompt and response? Can they run on streamed calls? Answers decide rows 13, 31 and the AccuKnox question.
2. **Session ID and tags in telemetry.** Can a request header be recorded on every call, including streamed and failed calls (feature request OI-09)? If not, is `traceparent` continued from the client for Claude Code, Codex and OpenCode? Rows 23, 24 and 25.
3. **Gateway-wide budget.** Does a `costLimit` with `scope: workspace` and the same policy `id` on several aliases keep one counter per caller across them? Can two cost limits (for example day and month) sit on one alias? Row 18.
4. **Where do prompt bodies land?** Which table holds them with `payloadCapture: true` (`OTelLogs` or `OTelSpans`), is there a size cap, and are streamed and failed calls complete? If bodies and usage rows share a table, how should the customer restrict who reads prompts? Rows 22, 28.
5. **Rolling 30 days.** Cost limits support fixed calendar periods only. Is a rolling window planned? Row 18.
6. **Counters across regions and instances.** Is a token or cost counter shared across regions? How large is the overshoot? Rows 19 and 33 (architect Q3).
7. **Content safety.** When does the consolidated policy ship? Does it include prompt-injection screening, and does it apply to Anthropic Messages and Responses bodies? Row 30.
8. **Images, embeddings, rerank.** How are image calls costed and limited? Are embedding tokens counted against budgets? Is Cohere rerank supported? Rows 4 to 6.
9. **AccuKnox.** The vendor's prompt firewall hooks into API Management. Can it work with the standalone AI Gateway, or does the customer need APIM in front or beside it?
10. **SKU.** Which SKU does Microsoft recommend for private networking and a multi-region design? The reference sample uses Premium and lab 01 omits the SKU.
11. **Inbound private endpoint.** It needs subscription access. What is the lead time, and what is the GA date?
12. **Copilot and identity.** Can the GitHub Copilot custom endpoint use Entra or a managed identity instead of a key? (Already an open action for Andrew and Wael from Dec 15.)
13. **Claude fidelity.** Do extended thinking, tool-call streaming and `cache_control` pass through the Anthropic route unchanged and meter correctly? Row 1 (architect Q1).
14. **Data residency for Claude.** The customer's developers are in India, Brazil, Japan and Australia. Is anything other than Global Standard, or US Data Zone, planned for Claude?
15. **Running next to LiteLLM, and APIM in front.** Microsoft's docs say AI Gateway and APIM can be used side by side for different traffic, but I found nothing on chaining them. Is APIM in front of AI Gateway (or AI Gateway in front of APIM or LiteLLM, as a custom provider) supported? Does a custom provider carry Anthropic Messages, or only OpenAI-format endpoints? the architect's own Q2 (LiteLLM behind APIM as an interim) is still unanswered. This is the "is APIM required" document already assigned to Matt and Andrew on Dec 15.
