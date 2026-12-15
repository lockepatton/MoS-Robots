import json 
import os

from langchain.chat_models.base import BaseChatModel

# Replaced by LP on 2026.12.14 5:39 PM to get describe_view up and running
# LLM_DEFAULT = "openai:gpt-5-mini"
# VLM_DEFAULT = "openai:gpt-5-mini"
LLM_DEFAULT = "openai:gpt-6.1-terra"
VLM_DEFAULT = "openai:gpt-6.1-terra"

def get_llm(provider: str, model: str) -> BaseChatModel:
    """Build a chat model for ``provider``:``model``.

    Every model in the process is constructed here (``get_llm_encoded`` /
    ``get_llm_env`` / ``get_vlm_env`` / ``LanguageModelService.from_defs`` all
    funnel through it). Constructing one needs that provider's credentials, so
    callers build lazily where the model may go unused.
    """
    if provider == "google":
        from langchain_google_genai import ChatGoogleGenerativeAI

        thinking_budget = os.environ.get("GEMINI_THINKING_BUDGET")
        thinking_budget = int(thinking_budget) if thinking_budget else None

        return ChatGoogleGenerativeAI(model=model, thinking_budget=thinking_budget)
    elif provider == "openai":
        from langchain_openai import ChatOpenAI

#         reasoning_effort = os.environ.get("OPENAI_REASONING_EFFORT", "minimal")
        reasoning_effort = os.environ.get("OPENAI_REASONING_EFFORT", "low") # Changed by LP on 2026.12.14 5:42 PM to try and change the openai tool from the depricated gpt-5-mini to the 6.1-terra
        return ChatOpenAI(
            model=model,
            reasoning={
                "effort": reasoning_effort,
            },
        )
    elif provider == "fireworks":
        from langchain_fireworks import ChatFireworks

        return ChatFireworks(model=model)
    elif provider == "groq":
        from langchain_groq import ChatGroq

        return ChatGroq(model=model, stop_sequences=None)
    elif provider == "ollama":
        from langchain_ollama import ChatOllama

        return ChatOllama(model=model)
    elif provider == "openrouter":
        from reasoning_core.llm.openrouter import ChatOpenRouter

        reasoning_effort = os.environ.get("OPENROUTER_REASONING_EFFORT", "low")
        extra_body = os.environ.get("OPENROUTER_EXTRA_BODY", "{}")
        return ChatOpenRouter(
            model=model,
            reasoning_effort=reasoning_effort,
            extra_body=json.loads(extra_body),
        )

    raise ValueError(f"Unknown model: {model}")


def _get_parts(text: str) -> tuple[str, str]:
    try:
        idx = text.index(":")
    except ValueError as e:
        raise ValueError(f"Unknown format: {text}") from e

    return text[:idx], text[idx + 1 :]


def get_llm_encoded(model: str) -> BaseChatModel:
    provider, model = _get_parts(model)
    return get_llm(provider, model)


def get_llm_env(
    model_def: tuple[str, str] | str | None = None,
) -> BaseChatModel:
    if model_def is None:
        model_def = os.environ.get("LLM_MODEL", LLM_DEFAULT)

    if isinstance(model_def, str):
        provider, model = _get_parts(model_def)
        assert provider and model
    else:
        provider, model = model_def

    return get_llm(provider, model)


def get_vlm_env(model_def: tuple[str, str] | str | None = None) -> BaseChatModel:
    if model_def is None:
        model_def = os.environ.get("VLM_MODEL", VLM_DEFAULT)

    if isinstance(model_def, str):
        provider, model = _get_parts(model_def)
        assert provider and model
    else:
        provider, model = model_def

    return get_llm(provider, model)
