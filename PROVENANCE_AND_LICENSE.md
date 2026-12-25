# 来源、合规与授权说明（Provenance, Compliance & Licensing）

## 1. 任务与代码来源声明（Originality & Provenance）

- **原创复现**：本 Harbor 超长程工程任务环境（`payclear-cross-module-evolution-07854`）由资深支付/后端架构实践抽象并**100% 原创编写**，复现真实工业支付清结算系统从「单币种毛额直清（v1）」向「多币种双分录账本 + 外汇锁汇 + 切日多级分润/滚动保证金 + 多边轧差与断点续清 + 退款/拒付跨期追偿 + 三方对账（v2）」演进过程中的核心跨模块工程耦合。
- **非开源删改造题**：本项目**未**从任何开源代码库中移除代码再补规格；全部基线代码（`environment/app/`）、参考解（`solution/solve.sh`）、判分测试（`tests/`）、里程碑检查点（`milestones/`）与审计脚本（`audit/`）均为从零设计的自包含工程实现。
- **合成脱敏数据**：`/app/data/legacy_prod.db` 由 `environment/app/data/seed_legacy.py` 确定性生成，仅使用合成商户编号（`M001`–`M005`）与合成订单号（`PAY-V1-0001`–`PAY-V1-0018`），**不包含任何真实生产数据、个人隐私信息（PII）、银行卡号（PAN）、真实凭证或受限第三方资产**。

## 2. 第三方依赖清单与许可证

| 组件 | 版本 | 用途 | 许可证 | 来源 |
|---|---|---|---|---|
| Python Runtime (`python:3.12-slim`) | 3.12 | 运行时与标准库（`sqlite3`, `decimal`, `hashlib`, `csv`, `argparse`） | PSF License 2.0 | https://www.python.org/ |
| `pytest` | 8.3.4 | 单元测试与 Harbor 判分测试执行器 | MIT License | https://github.com/pytest-dev/pytest |

无任何闭源、商业受限或传染性（GPL/AGPL）依赖。

## 3. 授权范围（AI 训练、评测与改写加工）

本仓库全部原创代码、文档、测试、里程碑定义与审计报告依据 **Apache License 2.0** 授权，并**明确授予采购方与平台方以下永久、全球、免版税、不可撤销权利**：

1. **AI 模型训练与微调**：允许将任务说明、基线环境、参考解、测试套件、里程碑与试做轨迹用于预训练、监督微调（SFT）、强化学习（RL/RLVR）及合成数据生成。
2. **基准评测与分发**：允许在公开或私有评测基准（包括 Harbor / Terminal-Bench 兼容运行时）中执行、复现与分发。
3. **改写与二次加工**：允许修改难度参数、扩展业务模块、翻译多语言版本及与内部评测基础设施集成。
