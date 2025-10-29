/*
 * Licensed to the Apache Software Foundation (ASF) under one or more
 * contributor license agreements.  See the NOTICE file distributed with
 * this work for additional information regarding copyright ownership.
 * The ASF licenses this file to You under the Apache License, Version 2.0
 * (the "License"); you may not use this file except in compliance with
 * the License.  You may obtain a copy of the License at
 *
 *    http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package org.apache.dolphinscheduler.server.master.processor.queue;

import org.apache.dolphinscheduler.common.Constants;
import org.apache.dolphinscheduler.common.thread.Stopper;
import org.apache.dolphinscheduler.common.thread.ThreadUtils;
import org.apache.dolphinscheduler.server.master.config.MasterConfig;
import org.apache.dolphinscheduler.server.master.runner.WorkflowExecuteThread;
import org.apache.dolphinscheduler.service.process.ProcessService;

import java.util.concurrent.BlockingQueue;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

import javax.annotation.PostConstruct;
import javax.annotation.PreDestroy;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.stereotype.Component;

import com.google.common.util.concurrent.FutureCallback;
import com.google.common.util.concurrent.Futures;
import com.google.common.util.concurrent.ListenableFuture;
import com.google.common.util.concurrent.ListeningExecutorService;
import com.google.common.util.concurrent.MoreExecutors;

import org.apache.dolphinscheduler.common.enums.Event;
import org.apache.dolphinscheduler.common.enums.ExecutionStatus;
import org.apache.dolphinscheduler.dao.entity.TaskInstance;
import org.apache.dolphinscheduler.remote.command.DBTaskResponseCommand;
import io.netty.channel.Channel;

/**
 * task manager
 */
@Component
public class TaskResponseService {

    /**
     * logger
     */
    private final Logger logger = LoggerFactory.getLogger(TaskResponseService.class);

    /**
     * attemptQueue
     */
    private final BlockingQueue<TaskResponseEvent> eventQueue = new LinkedBlockingQueue<>();

    /**
     * process service
     */
    @Autowired
    private ProcessService processService;

    @Autowired
    private MasterConfig masterConfig;

    /**
     * task response worker
     */
    private Thread taskResponseWorker;

    /**
     * event handler
     */
    private Thread taskResponseEventHandler;

    private ConcurrentHashMap<Integer, WorkflowExecuteThread> processInstanceMap;

    private final ConcurrentHashMap<String, TaskResponsePersistThread> taskResponseEventHandlerMap = new ConcurrentHashMap<>();

    private ListeningExecutorService listeningExecutorService;

    private ExecutorService eventExecService;

    /**
     * task response mapper
     */
    private final ConcurrentHashMap<Integer, TaskResponsePersistThread> processTaskResponseMap = new ConcurrentHashMap<>();

    public void init(ConcurrentHashMap<Integer, WorkflowExecuteThread> processInstanceMap) {
        if (this.processInstanceMap == null) {
            this.processInstanceMap = processInstanceMap;
        }
    }

    @PostConstruct
    public void start() {
        eventExecService = ThreadUtils.newDaemonFixedThreadExecutor("PersistEventState", masterConfig.getMasterPersistEventStateThreads());
        this.listeningExecutorService = MoreExecutors.listeningDecorator(eventExecService);
        this.taskResponseWorker = new TaskResponseWorker();
        this.taskResponseWorker.setName("TaskResponseWorker");
        this.taskResponseWorker.start();
        this.taskResponseEventHandler = new TaskResponseEventHandler();
        this.taskResponseEventHandler.setName("TaskResponseEventHandler");
        this.taskResponseEventHandler.start();
    }

    @PreDestroy
    public void stop() {
        try {
            this.taskResponseWorker.interrupt();
            this.taskResponseEventHandler.interrupt();
        } catch (Exception e) {
            logger.error("stop error:", e);
        }
        this.eventExecService.shutdown();
        long waitSec = 5;
        boolean terminated = false;
        try {
            terminated = eventExecService.awaitTermination(waitSec, TimeUnit.SECONDS);
        } catch (InterruptedException ignore) {
            Thread.currentThread().interrupt();
        }
        if (!terminated) {
            logger.warn("TaskResponseService: eventExecService shutdown without terminated: {}s, increase await time", waitSec);
        }
    }

    /**
     * put task to attemptQueue
     *
     * @param taskResponseEvent taskResponseEvent
     */
    public void addResponse(TaskResponseEvent taskResponseEvent) {
        try {
            eventQueue.put(taskResponseEvent);
            logger.debug("eventQueue size:{}", eventQueue.size());
        } catch (InterruptedException e) {
            logger.error("put task : {} error :{}", taskResponseEvent, e);
            Thread.currentThread().interrupt();
        }
    }

    /**
     * task worker thread
     */
    class TaskResponseWorker extends Thread {

        @Override
        public void run() {
            while (Stopper.isRunning()) {
                try {
                    // if not task , blocking here
                    TaskResponseEvent taskResponseEvent = eventQueue.take();
                    if (processInstanceMap.containsKey(taskResponseEvent.getProcessInstanceId())
                            && !processTaskResponseMap.containsKey(taskResponseEvent.getProcessInstanceId())) {
                        TaskResponsePersistThread taskResponsePersistThread = new TaskResponsePersistThread(
                                processService, processInstanceMap, taskResponseEvent.getProcessInstanceId());
                        processTaskResponseMap.put(taskResponseEvent.getProcessInstanceId(), taskResponsePersistThread);
                    }
                    TaskResponsePersistThread taskResponsePersistThread = processTaskResponseMap.get(taskResponseEvent.getProcessInstanceId());
                    if (null != taskResponsePersistThread) {
                        if (taskResponsePersistThread.addEvent(taskResponseEvent)) {
                            logger.debug("submit task response persist queue success, task instance id:{},process instance id:{}, state:{} ",
                                    taskResponseEvent.getTaskInstanceId(), taskResponseEvent.getProcessInstanceId(), taskResponseEvent.getState());
                        } else {
                            logger.error("submit task response persist queue error, task instance id:{},process instance id:{} ",
                                    taskResponseEvent.getTaskInstanceId(), taskResponseEvent.getProcessInstanceId());
                        }
                    } else {
                        // 新增逻辑：即使没有TaskResponsePersistThread，也要处理关键状态更新
                        // 直接处理STOP等重要事件的状态更新
                        handleOrphanedTaskResponse(taskResponseEvent);
                    }
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    break;
                } catch (Exception e) {
                    logger.error("persist task error", e);
                }
            }
            logger.info("StateEventResponseWorker stopped");
        }

        private void handleOrphanedTaskResponse(TaskResponseEvent taskResponseEvent) {
            try {
                Event event = taskResponseEvent.getEvent();
                Channel channel = taskResponseEvent.getChannel();
                int processInstanceId = taskResponseEvent.getProcessInstanceId();
                int taskInstanceId = taskResponseEvent.getTaskInstanceId();

                logger.warn("Handling orphaned task response - ProcessInstance: {}, TaskInstance: {}, Event: {}, State: {}", 
                           processInstanceId, taskInstanceId, event, taskResponseEvent.getState());

                TaskInstance taskInstance = processService.findTaskInstanceById(taskInstanceId);
                boolean result = true;

                // 直接处理关键的事件状态更新，绕过TaskResponsePersistThread
                switch (event) {
                    case RESULT:
                        // 处理任务执行结果响应
                        try {
                            if (taskInstance != null) {
                                result = processService.changeTaskState(taskInstance, taskResponseEvent.getState(),
                                        taskResponseEvent.getEndTime(),
                                        taskResponseEvent.getProcessId(),
                                        taskResponseEvent.getAppIds(),
                                        taskInstanceId,
                                        taskResponseEvent.getVarPool()
                                );
                                logger.info("Orphaned RESULT event processed - TaskInstance: {}, Host: {}, " +
                                           "OldState: {}, NewState: {}, Success: {}", 
                                           taskInstance.getId(), taskInstance.getHost(), 
                                           taskInstance.getState(), taskResponseEvent.getState(), result);
                            } else {
                                logger.warn("TaskInstance {} not found for orphaned RESULT event", taskInstanceId);
                            }
                            
                            // 发送响应给Worker
                            sendResponseToWorker(channel, result, taskInstanceId, taskInstance);
                            
                        } catch (Exception e) {
                            logger.error("Error processing orphaned RESULT event for TaskInstance: {}", taskInstanceId, e);
                            sendResponseToWorker(channel, false, taskInstanceId, taskInstance);
                        }
                        break;
                        
                    case ACK:
                        // 处理任务确认响应
                        try {
                            if (taskInstance != null) {
                                logger.info("Orphaned ACK event processed - TaskInstance: {}, Host: {}", 
                                           taskInstance.getId(), taskInstance.getHost());
                            }
                            // ACK事件通常不需要状态更新，只需要确认收到
                            sendResponseToWorker(channel, true, taskInstanceId, taskInstance);
                        } catch (Exception e) {
                            logger.error("Error processing orphaned ACK event for TaskInstance: {}", taskInstanceId, e);
                            sendResponseToWorker(channel, false, taskInstanceId, taskInstance);
                        }
                        break;
                        
                    default:
                        // 其他类型的事件记录并发送成功响应，避免Worker重试
                        logger.warn("Received orphaned task response event - ProcessInstance: {}, TaskInstance: {}, " +
                                   "Event: {}, State: {}", processInstanceId, taskInstanceId, event, taskResponseEvent.getState());
                        sendResponseToWorker(channel, true, taskInstanceId, taskInstance);
                        break;
                }
            } catch (Exception e) {
                logger.error("Error handling orphaned task response - ProcessInstance: {}, TaskInstance: {}, Event: {}", 
                            taskResponseEvent.getProcessInstanceId(), taskResponseEvent.getTaskInstanceId(), 
                            taskResponseEvent.getEvent(), e);
                // 即使出现异常，也尝试发送响应避免Worker重试
                try {
                    if (taskResponseEvent.getChannel() != null) {
                        sendResponseToWorker(taskResponseEvent.getChannel(), false, 
                                           taskResponseEvent.getTaskInstanceId(), null);
                    }
                } catch (Exception ex) {
                    logger.error("Failed to send error response to worker", ex);
                }
            }
        }

        private void sendResponseToWorker(Channel channel, boolean success, int taskInstanceId, TaskInstance taskInstance) {
            try {
                if (channel != null) {
                    ExecutionStatus status = success ? ExecutionStatus.SUCCESS : ExecutionStatus.FAILURE;
                    DBTaskResponseCommand responseCommand = new DBTaskResponseCommand(status.getCode(), taskInstanceId);
                    channel.writeAndFlush(responseCommand.convert2Command());
                    
                    String hostInfo = taskInstance != null ? taskInstance.getHost() : "unknown";
                    logger.debug("Sent {} response to worker for TaskInstance: {}, Host: {}", 
                               status, taskInstanceId, hostInfo);
                }
            } catch (Exception e) {
                logger.error("Failed to send response to worker for TaskInstance: {}", taskInstanceId, e);
            }
        }
    }

    /**
     * event handler thread
     */
    class TaskResponseEventHandler extends Thread {

        @Override
        public void run() {
            logger.info("event handler thread started");
            while (Stopper.isRunning()) {
                try {
                    eventHandler();

                    TimeUnit.MILLISECONDS.sleep(Constants.SLEEP_TIME_MILLIS);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    break;
                } catch (Exception e) {
                    logger.error("event handler thread error", e);
                }
            }
        }

        private void eventHandler() {

            for (TaskResponsePersistThread taskResponsePersistThread: processTaskResponseMap.values()) {

                if (taskResponseEventHandlerMap.containsKey(taskResponsePersistThread.getKey())) {
                    continue;
                }
                if (taskResponsePersistThread.eventSize() == 0) {
                    if (!processInstanceMap.containsKey(taskResponsePersistThread.getProcessInstanceId())) {
                        processTaskResponseMap.remove(taskResponsePersistThread.getProcessInstanceId());
                        logger.info("remove process instance: {}", taskResponsePersistThread.getProcessInstanceId());
                    }
                    continue;
                }
                logger.info("already exists handler process size:{}", taskResponseEventHandlerMap.size());
                taskResponseEventHandlerMap.put(taskResponsePersistThread.getKey(), taskResponsePersistThread);

                ListenableFuture future = listeningExecutorService.submit(taskResponsePersistThread);
                FutureCallback futureCallback = new FutureCallback() {
                    @Override
                    public void onSuccess(Object o) {
                        logger.info("persist events {} succeeded.", taskResponsePersistThread.getProcessInstanceId());
                        if (!processInstanceMap.containsKey(taskResponsePersistThread.getProcessInstanceId())) {
                            processTaskResponseMap.remove(taskResponsePersistThread.getProcessInstanceId());
                            logger.info("remove process instance: {}", taskResponsePersistThread.getProcessInstanceId());
                        }
                        taskResponseEventHandlerMap.remove(taskResponsePersistThread.getKey());
                    }

                    @Override
                    public void onFailure(Throwable throwable) {
                        logger.error("persist events failed: {}", throwable);
                        if (!processInstanceMap.containsKey(taskResponsePersistThread.getProcessInstanceId())) {
                            processTaskResponseMap.remove(taskResponsePersistThread.getProcessInstanceId());
                            logger.info("remove process instance: {}", taskResponsePersistThread.getProcessInstanceId());
                        }
                        taskResponseEventHandlerMap.remove(taskResponsePersistThread.getKey());
                    }
                };
                Futures.addCallback(future, futureCallback, listeningExecutorService);
            }
        }
    }

    public BlockingQueue<TaskResponseEvent> getEventQueue() {
        return eventQueue;
    }
}