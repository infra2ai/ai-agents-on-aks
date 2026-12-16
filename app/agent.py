"""A small AI agent that runs on Kubernetes and holds no API key.

The model decides which tool it needs, this code runs the tool, and the model writes the answer.
Sign-in: DefaultAzureCredential. On AKS it uses workload identity, on your laptop it uses your `az login`.
"""
import json
import os
from datetime import datetime
from zoneinfo import ZoneInfo

from azure.identity import DefaultAzureCredential, get_bearer_token_provider
from fastapi import FastAPI
from fastapi.responses import FileResponse
from openai import OpenAI
from pydantic import BaseModel, Field

# ---------- 1. The model: an address and a sign-in, no key ----------
token = get_bearer_token_provider(DefaultAzureCredential(), "https://ai.azure.com/.default")
client = OpenAI(base_url=os.environ["MODEL_ENDPOINT"], api_key=token)
MODEL = os.environ.get("MODEL_DEPLOYMENT", "gpt-5-mini")


# ---------- 2. The tools: plain Python functions ----------
def get_time(timezone: str) -> str:
    return datetime.now(ZoneInfo(timezone)).strftime("%H:%M")


def where_am_i() -> dict:
    return {"pod": os.environ.get("POD_NAME", "laptop"), "node": os.environ.get("NODE_NAME", "laptop")}


TOOLS = {"get_time": get_time, "where_am_i": where_am_i}
TOOL_SPECS = [
    {"type": "function", "name": "get_time", "description": "The current time in a time zone.",
     "parameters": {"type": "object", "required": ["timezone"],
                    "properties": {"timezone": {"type": "string", "description": "IANA name, for example Asia/Tokyo"}}}},
    {"type": "function", "name": "where_am_i", "description": "The Kubernetes pod and node this agent runs on.",
     "parameters": {"type": "object", "properties": {}}},
]


# ---------- 3. The agent loop ----------
def run_agent(question: str) -> dict:
    conversation = [{"role": "user", "content": question}]
    used = []
    for _ in range(5):  # a limit, so the agent can never loop forever
        reply = client.responses.create(
            model=MODEL, input=conversation, tools=TOOL_SPECS, max_output_tokens=1000,
            instructions="You are a helpful agent. Use a tool when it helps. Answer in one or two short sentences.")
        calls = [item for item in reply.output if item.type == "function_call"]
        if not calls:
            return {"answer": reply.output_text, "tools": used}
        conversation += reply.output
        for call in calls:
            try:
                result = TOOLS[call.name](**json.loads(call.arguments))
            except Exception as error:  # the model reads the error and can try again
                result = {"error": str(error)}
            used.append(call.name)
            print(f"tool={call.name} arguments={call.arguments} result={result}", flush=True)
            conversation.append({"type": "function_call_output", "call_id": call.call_id, "output": json.dumps(result)})
    return {"answer": "I stopped after five steps.", "tools": used}


# ---------- 4. The web service ----------
app = FastAPI()


class Question(BaseModel):
    question: str = Field(max_length=500)


@app.post("/ask")
def ask(body: Question) -> dict:
    return run_agent(body.question) | {"pod": os.environ.get("POD_NAME", "laptop")}


@app.get("/healthz")
def healthz() -> dict:
    return {"status": "ok"}


@app.get("/")
def page() -> FileResponse:
    return FileResponse("index.html")
