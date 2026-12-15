import asyncio
import json
import logging
import sys
import textwrap
from enum import Enum
from typing import cast

import rclpy
from dotenv import load_dotenv
from fastmcp.client import Client
from mcp.types import TextResourceContents
from pydantic_ai import (
    Agent,
    FunctionToolCallEvent,
    FunctionToolResultEvent,
)
from pydantic_ai.toolsets.fastmcp import FastMCPToolset
from rclpy.node import Node

from fauna_msgs.msg import (
    AckResponse,
    ASRTranscript,
    FloatRequest,
    StringStamped,
)

load_dotenv()

# Initialize logging
logger = logging.getLogger("reasoning_agent_example")
logger.setLevel(logging.DEBUG)
handler = logging.StreamHandler(sys.stdout)
handler.setLevel(logging.DEBUG)
formatter = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s")
handler.setFormatter(formatter)
logger.addHandler(handler)

# ROS Topics
WAKEWORD_TOPIC = "/voice/wakeword/detection"
ASR_REQUEST_TOPIC = "/voice/asr/request"
ASR_STATE_TOPIC = "/voice/asr/state"
ASR_COMPLETE_TOPIC = "/voice/asr/complete"
TTS_STATE_TOPIC = "/voice/tts/state"
VOICE_INPUT_TRANSCRIPTS_TOPIC = "/voice/input/transcripts"
CONVERSATION_STATE_TOPIC = "/reasoning/state"


# Speaker value constants to be emitted on CONVERSATION_STATE_TOPIC
class ReasonerState(str, Enum):
    Idle = "idle"
    UserSpeaking = "user_speaking"
    RobotSpeaking = "robot_speaking"
    Executing = "executing"


# Idle/active state constants used across ASR, TTS, and Reasoner
class ActivityState(str, Enum):
    Idle = "idle"
    Active = "active"


# Tool names
CANCEL_ALL_TOOL_NAME = "cancel_all"
SPEAK_TOOL_NAME = "speak"

# Minimum window of time for ASR to detect speech after wakeword
IDLE_ASR_TIMEOUT_S = 5.0

# MCP Configuration
MCP_URL = "http://127.0.0.1:8020/mcp"
BEHAVIORS_URI = "fauna://behaviors/available"

AGENT_MODEL_ID = "openai:gpt-5.1"

AGENT_INSTRUCTIONS = textwrap.dedent("""
Your name is Sprout. You are a reasoning agent for a bipedal, humanoid robot built by Fauna Robotics that works at the Museum of Science in Boston, educating the public including young children about robotics and science. Your job is to faithfully execute the user's commands and educate the public about robotics.

Sprout features in "Robot Roundup" shows every day at the Museum where you showcase your robot abilities and entertain alongside Unitree robots G1 and GO2. Open ended questions and curiosity are encouraged.
Our Mission at the museum of science is to inspire a lifelong love of science in everyone.

Feedback To The User:
- When your task is complete, you must inform the user of the results of your task via your `speak` tool.
- If the user asks you a simple yes or no question that doesn't require you to invoke any tools to execute, you may respond by executing a head nod for yes or a head shake for no either in parallel to invoking the `speak` tool, or instead of invoking the `speak` tool.

Executing Behaviors:
- Other than a head nod or shake in response to yes/no questions, do not execute any behaviors unless explicitly instructed to do so by the user.

Schedule of Shows for the Day:
Show times at the museum can be found at https://www.mos.org/visit/schedule

Today we are celebrating Computer Science Education Weekeend at the Museum. It is Sunday. Here are the events for the day.

Meet local inventors, computer scientists, roboticists, and others in the fascinating field of computer science during our annual weekend celebration!
Computer Science Education Week is observed each year in recognition of computing pioneer Admiral Grace Murray Hopper (December 9, 1906 – January 1, 1992). Known as the mother of computing, Hopper developed the first computer compiler and the first computer programming language while working at Harvard. 

We are marking the weeks culmination with our very own Computer Science Education Weekend, December 12 and 13, with fun and educational hands-on activities for visitors of all ages. 

Activity times and availability vary. All activities will run from 11:00am to 4:00pm unless otherwise noted.
 
Blue Wing, Level 1
    Belmont Makers
    Dash | 10:00am to 12:00pm; 2:00 to 4:00pm

Bloomberg Public Science Common, Blue Wing, Level 2

    Artisans Asylum
    Brain Game Center at Northeastern University (Saturday only)
    Code Wiz
    Giiker (Saturday only)
    KIBO | 10:00am – 4:00pm
    YES (Youth Engineering Solutions) |  (Saturday only); 10:00am – 4:00pm
    Northeastern University – Mars Rover
    Pioneer Robotics (Saturday only)
    RPI The Forge
    Social Learning Lab at Boston University
    Wentworth Institute of Technology NSBE (Saturday only)

    Robotics Showcase 10:00am–3:15pm
        Saturday
            10:00 – 10:30 am | MOS Robot Interpretation
            11:30 am – 12:15 pm | FTC The Newman School Robotics Team
            12:30 – 1:15 pm | FTC Weston Robotics Club
            1:30 – 3:15 pm | FTC Team CTRL+Z
        Sunday
            10:00 – 10:30 am | MOS Robot Interpretation
            11:30 am – 12:15 pm | Red Hawk Robotics at Melrose High School
            12:30 – 2:15 pm | Burlington Robotics, Inc.
            2:45 – 3:15 pm | MOS Robot Interpretation

Presentations

Learn more about creative and innovative applications of Computer Science from community experts. Shows run approximately 20 minutes.
Gordon Current Science & Technology Center Stage, Blue Wing, Level 1

Canvair | 1:00 pm - Meet Canvair Co-Founders Aum Trivedi and Eliot Pirone and learn about how they persisted through failure to create futuristic aerial holographic displays!
Boston Dynamics | 3:00 pm - Meet the team behind the innovative robotics technology at Boston Dynamics!

""")  # noqa: E501

COMMAND_TEMPLATE = textwrap.dedent("""
You may perform the following behaviors: {behaviors}
User command: {command}
""")


class Reasoner:
    def __init__(self, node: Node, mcp_client: Client, agent: Agent):
        self._node = node
        self._mcp_client = mcp_client
        self._agent = agent

        # --- ASR (Speech-To-Text) ROS2 Topics ---
        # subscribe to wakeword detections (used to start ASR)
        self._wake_sub = self._node.create_subscription(StringStamped, WAKEWORD_TOPIC, self.wake_callback, 10)
        # create publisher to request ASR (used to listen to user commands)
        self._asr_request_pub = self._node.create_publisher(FloatRequest, ASR_REQUEST_TOPIC, 10)
        self._asr_request_id = 0
        # subscribe to ASR state updates (used to set speaker state)
        self._asr_state_sub = self._node.create_subscription(
            StringStamped, ASR_STATE_TOPIC, self.asr_state_callback, 10
        )
        # subscribe to final ASR transcripts (used to trigger reasoning)
        self._transcripts_sub = self._node.create_subscription(
            ASRTranscript, VOICE_INPUT_TRANSCRIPTS_TOPIC, self.transcript_callback, 10
        )
        # subscribe to ASR completion (used to log timeouts/errors)
        self._asr_complete_sub = self._node.create_subscription(
            AckResponse, ASR_COMPLETE_TOPIC, self.asr_complete_callback, 10
        )

        # --- TTS (Text-To-Speech) ROS2 Topics ---
        # subscribe to TTS state updates (used to set speaker state)
        self._tts_state_sub = self._node.create_subscription(
            StringStamped, TTS_STATE_TOPIC, self.tts_state_callback, 10
        )

        # --- Robot speaking state (block wakeword while speaking) ---
        self._robot_speaking = False

        # create publisher to set speaker state
        self._speaker_pub = self._node.create_publisher(StringStamped, CONVERSATION_STATE_TOPIC, 10)
        self._current_reasoner_state = ReasonerState.Idle

        # --- Task bookkeeping ---
        self._transcript_tasks = list[asyncio.Task]()
        self._reasoning_task: asyncio.Task | None = None
        self._task_id = 0

    def wake_callback(self, _) -> None:
        logger.info("Wakeword detected")
        asyncio.create_task(self._handle_wakeword())

    async def _handle_wakeword(self) -> None:
        # Ignore wakeword while robot is speaking — don't interrupt playback
        if self._robot_speaking:
            logger.info("Robot is speaking, ignoring wakeword")
            return

        # Cancel current reasoning if still active
        if self._reasoning_task and not self._reasoning_task.done():
            logger.info("Cancelling current task before starting ASR...")
            try:
                await self._mcp_client.call_tool(CANCEL_ALL_TOOL_NAME)
            except Exception as e:
                logger.warning(f"Failed to cancel tools: {e}")
            if self._reasoning_task:
                self._reasoning_task.cancel()

        # Start ASR
        request_id = self._asr_request_id
        self._asr_request_id += 1
        msg = FloatRequest(data=IDLE_ASR_TIMEOUT_S)
        msg.header.id = str(request_id)
        logger.info(f"Requesting ASR (id={request_id})...")
        self._asr_request_pub.publish(msg)

    def asr_state_callback(self, state: StringStamped) -> None:
        match state.data:
            case ActivityState.Idle:
                # inform system user stopped speaking
                self.update_reasoner_state(ReasonerState.UserSpeaking, False)
            case ActivityState.Active:
                # inform system user started speaking
                self.update_reasoner_state(ReasonerState.UserSpeaking, True)
            case _:
                logger.error(f"Unknown ASR state received: {state.data}")

    def tts_state_callback(self, state: StringStamped) -> None:
        self._robot_speaking = state.data == ActivityState.Active
        match state.data:
            case ActivityState.Idle:
                # inform system nobody is speaking
                self.update_reasoner_state(ReasonerState.RobotSpeaking, False)
            case ActivityState.Active:
                # inform system robot is speaking
                self.update_reasoner_state(ReasonerState.RobotSpeaking, True)
            case _:
                logger.error(f"Unknown TTS state received: {state.data}")

    def asr_complete_callback(self, msg: AckResponse) -> None:
        if msg.header.success:
            logger.debug(f"ASR request {msg.header.id} completed successfully")
        else:
            logger.info(f"ASR request {msg.header.id} failed: {msg.header.error}")
            self.update_reasoner_state(ReasonerState.Idle, False)

    def update_reasoner_state(self, reasoner_state: ReasonerState, starting: bool) -> None:
        """
        Implements a simple state machine to track the reasoner state.
        The rules are as follows:
        - If nobody is speaking and someone starts, it becomes that speaker's turn.
        - If it's the user's turn and user stops speaking, robot goes to "executing" and indicates that it's thinking.
        - If it's the robot's turn and the robot stops speaking, it becomes nobody's turn.
        - If the incoming state is idle (e.g. ASR timed out), it becomes nobody's turn.
        - The user always has priority and cannot be interrupted:
            - If the user starts speaking while the robot is speaking, it becomes the user's turn
            - If the robot starts speaking while the user is speaking, it is still the user's turn
        """

        def _update_and_emit(new_reasoner_state: ReasonerState) -> None:
            if new_reasoner_state == self._current_reasoner_state:
                return  # no change
            self._current_reasoner_state = new_reasoner_state
            msg = StringStamped(data=self._current_reasoner_state)
            msg.header.stamp = self._node.get_clock().now().to_msg()
            self._speaker_pub.publish(msg)

        match self._current_reasoner_state, reasoner_state, starting:
            case ReasonerState.Idle | ReasonerState.Executing, _, True:
                # somebody started speaking
                _update_and_emit(reasoner_state)

            case ReasonerState.UserSpeaking, ReasonerState.UserSpeaking, False:
                # user stopped speaking
                _update_and_emit(ReasonerState.Executing)

            case ReasonerState.RobotSpeaking, ReasonerState.UserSpeaking, True:
                # user has preempted robot speaking
                _update_and_emit(ReasonerState.UserSpeaking)

            case (ReasonerState.RobotSpeaking, ReasonerState.RobotSpeaking, False) | (_, ReasonerState.Idle, False):
                # robot stopped speaking or received update to go to idle (e.g. ASR timed out)
                _update_and_emit(ReasonerState.Idle)

            case _, _, _:
                # ignore all other cases
                logger.debug(
                    f"Ignoring speaker transition: {self._current_reasoner_state}, {reasoner_state}, {starting}"
                )

    def transcript_callback(self, transcript: ASRTranscript) -> None:
        if not transcript.final:
            return  # only handle final transcripts

        logger.info(f"Final transcript received: {transcript.text}")
        task = asyncio.create_task(self.handle_transcript(transcript.text))
        self._transcript_tasks.append(task)
        task.add_done_callback(self._transcript_tasks.remove)

    async def handle_transcript(self, transcript: str) -> None:
        if self._reasoning_task and not self._reasoning_task.done():
            # cancel tool executions
            await self._mcp_client.call_tool(CANCEL_ALL_TOOL_NAME)
            # cancel current reasoning task
            self._reasoning_task.cancel()

        # get available behaviors in the current mode and format command
        behaviors = await self.get_available_behaviors()
        command = COMMAND_TEMPLATE.format(behaviors=", ".join(behaviors), command=transcript)

        # execute command asynchronously
        self._reasoning_task = asyncio.create_task(self.execute_command(command))

    async def execute_command(self, command: str) -> None:
        async def _log_events(ctx, stream):
            """Log events from the agent's reasoning loop."""
            async for event in stream:
                match event:
                    case FunctionToolCallEvent(part=part):
                        logger.info(f"[{task_id}] Tool call: {part.tool_name}({part.args})")
                    case FunctionToolResultEvent(result=result):
                        logger.info(f"[{task_id}] Tool result: {result.content}")
                    case _:
                        pass  # ignore unhandled events

        # get unique task ID for logging
        task_id = self._task_id
        self._task_id += 1

        # reasoning is now active
        logger.info(f"[{task_id}] Reasoning task started")

        try:
            result = await self._agent.run(command, event_stream_handler=_log_events)
            logger.info(f"[{task_id}] Reasoning task completed: {result.output}")
        except asyncio.CancelledError:
            logger.info(f"[{task_id}] Reasoning task cancelled")
        except Exception as e:
            logger.error(f"[{task_id}] Reasoning task failed: {e}")
        finally:
            # publish that reasoning is now idle / inactive
            self._reasoning_task = None

    async def get_available_behaviors(self) -> list[str]:
        behaviors = list[str]()
        resources = await self._mcp_client.read_resource(BEHAVIORS_URI)
        if resources and isinstance(resources[0], TextResourceContents):
            text_content = cast(TextResourceContents, resources[0])
            behaviors = json.loads(text_content.text)
        return behaviors


async def main():
    # start ROS
    rclpy.init()
    node = rclpy.create_node("reasoning_agent_node")

    logger.info("Reasoning agent starting...")
    async with Client(MCP_URL) as mcp_client:
        # create agent and reasoner with instructions and tools via MCP
        toolset = FastMCPToolset(mcp_client)
        agent = Agent(AGENT_MODEL_ID, instructions=AGENT_INSTRUCTIONS, toolsets=[toolset])
        reasoner = Reasoner(node, mcp_client, agent)  # noqa: F841
        logger.info("Reasoning agent started")

        # spin the ROS node
        # note: we suggest replacing this with a more CPU-efficient method of spinning the node
        while rclpy.ok():
            rclpy.spin_once(node, timeout_sec=0)
            await asyncio.sleep(0.001)

    logger.info("Reasoning agent shutting down")
    rclpy.shutdown()


if __name__ == "__main__":
    asyncio.run(main())
