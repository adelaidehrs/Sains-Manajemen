#property copyright "Project 1 - Sains Manajemen"
#property version   "1.00"
#property strict
#property description "MA Crossover EA with risk-based position sizing, optional higher-timeframe trend filter, and percentage-based trailing stop."

#include <Trade/Trade.mqh>

enum ENUM_RISK_MODE
  {
   RISK_PERCENT_EQUITY = 0,
   RISK_FIXED_MONEY    = 1
  };

enum ENUM_CROSS_SIGNAL
  {
   CROSS_NONE = 0,
   CROSS_BUY  = 1,
   CROSS_SELL = 2
  };

input group "General Settings"
input ulong               InpMagicNumber     = 26090702;
input int                 InpDeviationPoints = 10;
input int                 InpMaxSpreadPoints = 0;
input bool                InpOnePositionOnly = true;

input group "MA Crossover Signal"
input ENUM_TIMEFRAMES     InpSignalTimeframe = PERIOD_H1;
input int                 InpFastMAPeriod    = 10;
input int                 InpSlowMAPeriod    = 30;
input ENUM_MA_METHOD      InpMAMethod        = MODE_SMA;
input ENUM_APPLIED_PRICE  InpMAAppliedPrice  = PRICE_CLOSE;

input group "Trend Filter (optional)"
input bool                InpUseTrendFilter  = false;
input int                 InpFilterMAPeriod  = 50;
input ENUM_TIMEFRAMES     InpFilterTimeframe = PERIOD_D1;
input ENUM_MA_METHOD      InpFilterMAMethod  = MODE_SMA;

input group "Risk Management"
input ENUM_RISK_MODE      InpRiskMode          = RISK_PERCENT_EQUITY;
input double               InpRiskPercent       = 1.0;
input double               InpRiskMoney         = 10.0;
input double               InpStopLossPercent   = 5.0;
input double               InpTakeProfitPercent = 1.0;

input group "Trailing Stop"
input double               InpTrailingTriggerPercent  = 0.5;
input double               InpTrailingDistancePercent = 0.1;
input double               InpTrailingStepPercent     = 0.05;

CTrade g_trade;
int    g_fastHandle   = INVALID_HANDLE;
int    g_slowHandle   = INVALID_HANDLE;
int    g_filterHandle = INVALID_HANDLE;

double g_lastAsk = 0.0;
double g_lastBid = 0.0;

// --- Signal is evaluated once per closed bar and then held as
//     "pending" until it can actually be acted on (position slot free,
//     spread acceptable). This keeps entries tied to genuine crossover
//     events instead of re-testing the same cross every tick.
ENUM_CROSS_SIGNAL g_pendingSignal      = CROSS_NONE;
datetime          g_lastSignalBarTime  = 0;

//+------------------------------------------------------------------+
//| Expert initialization                                            |
//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpFastMAPeriod < 1 || InpSlowMAPeriod < 1)
     {
      Print("Initialization failed: MA periods must be at least 1.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpFastMAPeriod >= InpSlowMAPeriod)
      Print("Warning: InpFastMAPeriod is not smaller than InpSlowMAPeriod. The EA will still run, but this is not a typical crossover configuration.");

   if(InpStopLossPercent < 0.0)
     {
      Print("Initialization failed: InpStopLossPercent cannot be negative.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpTakeProfitPercent < 0.0)
     {
      Print("Initialization failed: InpTakeProfitPercent cannot be negative.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpTrailingTriggerPercent < 0.0 || InpTrailingDistancePercent < 0.0 || InpTrailingStepPercent < 0.0)
     {
      Print("Initialization failed: trailing stop percentages cannot be negative.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpRiskMode == RISK_PERCENT_EQUITY && InpRiskPercent <= 0.0)
     {
      Print("Initialization failed: InpRiskPercent must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpRiskMode == RISK_FIXED_MONEY && InpRiskMoney <= 0.0)
     {
      Print("Initialization failed: InpRiskMoney must be greater than zero.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   if(InpUseTrendFilter && InpFilterMAPeriod < 1)
     {
      Print("Initialization failed: InpFilterMAPeriod must be at least 1.");
      return(INIT_PARAMETERS_INCORRECT);
     }

   g_fastHandle = iMA(_Symbol, InpSignalTimeframe, InpFastMAPeriod, 0, InpMAMethod, InpMAAppliedPrice);
   g_slowHandle = iMA(_Symbol, InpSignalTimeframe, InpSlowMAPeriod, 0, InpMAMethod, InpMAAppliedPrice);

   if(g_fastHandle == INVALID_HANDLE || g_slowHandle == INVALID_HANDLE)
     {
      PrintFormat("Initialization failed: unable to create MA handles. Error=%d", GetLastError());
      return(INIT_FAILED);
     }

   if(InpUseTrendFilter)
     {
      g_filterHandle = iMA(_Symbol, InpFilterTimeframe, InpFilterMAPeriod, 0, InpFilterMAMethod, PRICE_CLOSE);

      if(g_filterHandle == INVALID_HANDLE)
        {
         PrintFormat("Initialization failed: unable to create filter MA handle. Error=%d", GetLastError());
         return(INIT_FAILED);
        }
     }

   g_trade.SetExpertMagicNumber((long)InpMagicNumber);
   g_trade.SetDeviationInPoints(InpDeviationPoints);
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.SetAsyncMode(false);

   MqlTick tick;
   if(SymbolInfoTick(_Symbol, tick))
     {
      g_lastAsk = tick.ask;
      g_lastBid = tick.bid;
     }

   // Prime state immediately so a restart mid-session does not miss a
   // crossover that already completed on the last closed bar.
   g_lastSignalBarTime = iTime(_Symbol, InpSignalTimeframe, 0);
   g_pendingSignal      = DetectCrossSignal();

   PrintFormat("MA Crossover EA initialized. Symbol=%s, Magic=%I64u, Signal timeframe=%s, Fast=%d, Slow=%d",
               _Symbol,
               InpMagicNumber,
               EnumToString(InpSignalTimeframe),
               InpFastMAPeriod,
               InpSlowMAPeriod);

   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| Expert deinitialization                                          |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(g_fastHandle != INVALID_HANDLE)
     {
      IndicatorRelease(g_fastHandle);
      g_fastHandle = INVALID_HANDLE;
     }

   if(g_slowHandle != INVALID_HANDLE)
     {
      IndicatorRelease(g_slowHandle);
      g_slowHandle = INVALID_HANDLE;
     }

   if(g_filterHandle != INVALID_HANDLE)
     {
      IndicatorRelease(g_filterHandle);
      g_filterHandle = INVALID_HANDLE;
     }
  }

//+------------------------------------------------------------------+
//| Returns true once per new bar on the signal timeframe            |
//+------------------------------------------------------------------+
bool IsNewSignalBar()
  {
   datetime t = iTime(_Symbol, InpSignalTimeframe, 0);
   if(t != 0 && t != g_lastSignalBarTime)
     {
      g_lastSignalBarTime = t;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Detect a fast/slow MA crossover using the last two closed bars   |
//+------------------------------------------------------------------+
ENUM_CROSS_SIGNAL DetectCrossSignal()
  {
   if(g_fastHandle == INVALID_HANDLE || g_slowHandle == INVALID_HANDLE)
      return(CROSS_NONE);

   if(BarsCalculated(g_fastHandle) < 3 || BarsCalculated(g_slowHandle) < 3)
      return(CROSS_NONE);

   double fast[];
   double slow[];
   ArraySetAsSeries(fast, true);
   ArraySetAsSeries(slow, true);

   // Index 1 = most recently closed bar, index 2 = bar before that.
   // Index 0 (still forming) is intentionally never used, to avoid
   // repainting the signal.
   if(CopyBuffer(g_fastHandle, 0, 1, 2, fast) != 2)
      return(CROSS_NONE);

   if(CopyBuffer(g_slowHandle, 0, 1, 2, slow) != 2)
      return(CROSS_NONE);

   double diffPrev = fast[1] - slow[1];
   double diffCurr = fast[0] - slow[0];

   if(diffPrev <= 0.0 && diffCurr > 0.0)
      return(CROSS_BUY);

   if(diffPrev >= 0.0 && diffCurr < 0.0)
      return(CROSS_SELL);

   return(CROSS_NONE);
  }

//+------------------------------------------------------------------+
//| Check the optional higher-timeframe trend filter                 |
//+------------------------------------------------------------------+
bool PassesTrendFilter(const bool isBuy, const double comparePrice)
  {
   if(!InpUseTrendFilter)
      return(true);

   if(g_filterHandle == INVALID_HANDLE)
     {
      Print("Trend filter enabled but handle is invalid. Entry skipped.");
      return(false);
     }

   if(BarsCalculated(g_filterHandle) < InpFilterMAPeriod)
      return(false);

   double buffer[];
   ArraySetAsSeries(buffer, true);

   if(CopyBuffer(g_filterHandle, 0, 1, 1, buffer) != 1)
      return(false);

   double filterMA = buffer[0];

   if(isBuy)
      return(comparePrice > filterMA);

   return(comparePrice < filterMA);
  }

//+------------------------------------------------------------------+
//| Main tick handler                                                |
//+------------------------------------------------------------------+
void OnTick()
  {
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return;

   ManageOpenPositions(tick);

   if(IsNewSignalBar())
      g_pendingSignal = DetectCrossSignal();

   if(g_pendingSignal != CROSS_NONE)
     {
      if(CanOpenNewPosition() && IsSpreadAcceptable(tick))
        {
         bool   isBuy        = (g_pendingSignal == CROSS_BUY);
         double comparePrice = isBuy ? tick.ask : tick.bid;

         if(PassesTrendFilter(isBuy, comparePrice))
           {
            if(isBuy)
               TryOpenBuy(tick);
            else
               TryOpenSell(tick);
           }

         // One evaluation per crossover event - consumed here whether
         // or not the filter allowed the trade, so the same signal is
         // not re-tested tick after tick within the same bar.
         g_pendingSignal = CROSS_NONE;
        }
     }

   UpdatePreviousTickPrices(tick);
  }

//+------------------------------------------------------------------+
//| Update latest observed bid and ask                               |
//+------------------------------------------------------------------+
void UpdatePreviousTickPrices(const MqlTick &tick)
  {
   g_lastAsk = tick.ask;
   g_lastBid = tick.bid;
  }

//+------------------------------------------------------------------+
//| Open Buy position                                                |
//+------------------------------------------------------------------+
void TryOpenBuy(const MqlTick &tick)
  {
   double entryPrice = tick.ask;
   double stopLoss   = CalculateStopLoss(ORDER_TYPE_BUY, entryPrice);
   double takeProfit = CalculateTakeProfit(ORDER_TYPE_BUY, entryPrice);

   if(!AreTradeLevelsValid(ORDER_TYPE_BUY, entryPrice, stopLoss, takeProfit))
      return;

   double volume = CalculateRiskVolume(ORDER_TYPE_BUY, entryPrice, stopLoss);
   if(volume <= 0.0)
      return;

   if(!HasSufficientMargin(ORDER_TYPE_BUY, volume, entryPrice))
      return;

   string comment = BuildTradeComment("B");

   ResetLastError();

   bool requestSent = g_trade.Buy(volume,
                                  _Symbol,
                                  0.0,
                                  stopLoss,
                                  takeProfit,
                                  comment);

   if(requestSent && IsTradeResultSuccessful())
     {
      PrintFormat("BUY opened. Volume=%.2f, Estimated entry=%.5f, SL=%.5f, TP=%.5f",
                  volume,
                  entryPrice,
                  stopLoss,
                  takeProfit);
     }
   else
     {
      PrintTradeFailure("BUY");
     }
  }

//+------------------------------------------------------------------+
//| Open Sell position                                               |
//+------------------------------------------------------------------+
void TryOpenSell(const MqlTick &tick)
  {
   double entryPrice = tick.bid;
   double stopLoss   = CalculateStopLoss(ORDER_TYPE_SELL, entryPrice);
   double takeProfit = CalculateTakeProfit(ORDER_TYPE_SELL, entryPrice);

   if(!AreTradeLevelsValid(ORDER_TYPE_SELL, entryPrice, stopLoss, takeProfit))
      return;

   double volume = CalculateRiskVolume(ORDER_TYPE_SELL, entryPrice, stopLoss);
   if(volume <= 0.0)
      return;

   if(!HasSufficientMargin(ORDER_TYPE_SELL, volume, entryPrice))
      return;

   string comment = BuildTradeComment("S");

   ResetLastError();

   bool requestSent = g_trade.Sell(volume,
                                   _Symbol,
                                   0.0,
                                   stopLoss,
                                   takeProfit,
                                   comment);

   if(requestSent && IsTradeResultSuccessful())
     {
      PrintFormat("SELL opened. Volume=%.2f, Estimated entry=%.5f, SL=%.5f, TP=%.5f",
                  volume,
                  entryPrice,
                  stopLoss,
                  takeProfit);
     }
   else
     {
      PrintTradeFailure("SELL");
     }
  }

//+------------------------------------------------------------------+
//| Calculate initial stop loss (0 = no SL, per inputs)               |
//+------------------------------------------------------------------+
double CalculateStopLoss(const ENUM_ORDER_TYPE orderType, const double entryPrice)
  {
   if(InpStopLossPercent <= 0.0)
      return(0.0);

   double distance = entryPrice * InpStopLossPercent / 100.0;
   double stopLoss = 0.0;

   if(orderType == ORDER_TYPE_BUY)
      stopLoss = entryPrice - distance;
   else
      stopLoss = entryPrice + distance;

   return(NormalizeDouble(stopLoss, _Digits));
  }

//+------------------------------------------------------------------+
//| Calculate initial take profit (0 = no TP, per inputs)             |
//+------------------------------------------------------------------+
double CalculateTakeProfit(const ENUM_ORDER_TYPE orderType, const double entryPrice)
  {
   if(InpTakeProfitPercent <= 0.0)
      return(0.0);

   double distance   = entryPrice * InpTakeProfitPercent / 100.0;
   double takeProfit = 0.0;

   if(orderType == ORDER_TYPE_BUY)
      takeProfit = entryPrice + distance;
   else
      takeProfit = entryPrice - distance;

   return(NormalizeDouble(takeProfit, _Digits));
  }

//+------------------------------------------------------------------+
//| Validate initial trade levels                                    |
//+------------------------------------------------------------------+
bool AreTradeLevelsValid(const ENUM_ORDER_TYPE orderType,
                         const double entryPrice,
                         const double stopLoss,
                         const double takeProfit)
  {
   int    stopsLevelPoints = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double minDistance      = stopsLevelPoints * _Point;

   if(orderType == ORDER_TYPE_BUY)
     {
      if(stopLoss > 0.0 && (stopLoss >= entryPrice || (entryPrice - stopLoss) < minDistance))
        {
         Print("BUY stop loss is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }

      if(takeProfit > 0.0 && (takeProfit <= entryPrice || (takeProfit - entryPrice) < minDistance))
        {
         Print("BUY take profit is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }
     }
   else
     {
      if(stopLoss > 0.0 && (stopLoss <= entryPrice || (stopLoss - entryPrice) < minDistance))
        {
         Print("SELL stop loss is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }

      if(takeProfit > 0.0 && (takeProfit >= entryPrice || (entryPrice - takeProfit) < minDistance))
        {
         Print("SELL take profit is invalid, too close, or on the incorrect side of entry.");
         return(false);
        }
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Calculate lot volume based on selected risk method.               |
//| If no stop loss is defined (InpStopLossPercent = 0) there is no   |
//| price distance to base a risk-% or fixed-money calculation on,    |
//| so volume falls back to the broker's minimum lot in that case.    |
//+------------------------------------------------------------------+
double CalculateRiskVolume(const ENUM_ORDER_TYPE orderType,
                           const double entryPrice,
                           const double stopLoss)
  {
   if(stopLoss <= 0.0)
      return(NormalizeVolumeDown(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN)));

   double riskAmount = 0.0;

   if(InpRiskMode == RISK_PERCENT_EQUITY)
      riskAmount = AccountInfoDouble(ACCOUNT_EQUITY) * InpRiskPercent / 100.0;
   else
      riskAmount = InpRiskMoney;

   if(riskAmount <= 0.0)
      return(0.0);

   double calculatedProfit = 0.0;

   if(!OrderCalcProfit(orderType,
                       _Symbol,
                       1.0,
                       entryPrice,
                       stopLoss,
                       calculatedProfit))
     {
      PrintFormat("OrderCalcProfit failed. Error=%d", GetLastError());
      return(0.0);
     }

   double lossPerLot = MathAbs(calculatedProfit);

   if(lossPerLot <= 0.0)
     {
      Print("Unable to determine loss per lot.");
      return(0.0);
     }

   double rawVolume = riskAmount / lossPerLot;
   double volume    = NormalizeVolumeDown(rawVolume);

   if(volume <= 0.0)
     {
      PrintFormat("Calculated volume is below broker minimum. Raw volume=%.8f", rawVolume);
      return(0.0);
     }

   return(volume);
  }

//+------------------------------------------------------------------+
//| Normalize trade volume down to valid broker step                 |
//+------------------------------------------------------------------+
double NormalizeVolumeDown(const double volume)
  {
   double minVolume  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxVolume  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double volumeStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(minVolume <= 0.0 || maxVolume <= 0.0 || volumeStep <= 0.0)
     {
      Print("Invalid volume configuration supplied by broker.");
      return(0.0);
     }

   double cappedVolume = MathMin(volume, maxVolume);
   double stepCount    = MathFloor((cappedVolume + 1e-12) / volumeStep);
   double normalized   = stepCount * volumeStep;

   normalized = NormalizeDouble(normalized, GetVolumeDigits(volumeStep));

   if(normalized < minVolume)
      return(0.0);

   return(normalized);
  }

//+------------------------------------------------------------------+
//| Determine the number of volume decimals                          |
//+------------------------------------------------------------------+
int GetVolumeDigits(const double volumeStep)
  {
   if(volumeStep >= 1.0)
      return(0);

   int    digits = 0;
   double value  = volumeStep;

   while(value < 1.0 && digits < 8)
     {
      value *= 10.0;
      digits++;
     }

   return(digits);
  }

//+------------------------------------------------------------------+
//| Verify available free margin                                     |
//+------------------------------------------------------------------+
bool HasSufficientMargin(const ENUM_ORDER_TYPE orderType,
                         const double volume,
                         const double entryPrice)
  {
   double requiredMargin = 0.0;

   if(!OrderCalcMargin(orderType,
                       _Symbol,
                       volume,
                       entryPrice,
                       requiredMargin))
     {
      PrintFormat("OrderCalcMargin failed. Error=%d", GetLastError());
      return(false);
     }

   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);

   if(requiredMargin > freeMargin)
     {
      PrintFormat("Insufficient margin. Required=%.2f, Available=%.2f", requiredMargin, freeMargin);
      return(false);
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Determine whether a new EA position may be opened                |
//+------------------------------------------------------------------+
bool CanOpenNewPosition()
  {
   bool ownPositionExists = false;
   int  totalPositions    = PositionsTotal();

   for(int index = 0; index < totalPositions; index++)
     {
      ulong ticket = PositionGetTicket(index);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;

      ulong positionMagic = (ulong)PositionGetInteger(POSITION_MAGIC);

      if(positionMagic == InpMagicNumber)
        {
         ownPositionExists = true;

         if(InpOnePositionOnly)
            return(false);
        }
      else
        {
         ENUM_ACCOUNT_MARGIN_MODE marginMode = (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);

         if(marginMode != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
           {
            Print("New entry skipped: another strategy has an existing position on this symbol in a netting account.");
            return(false);
           }
        }
     }

   if(InpOnePositionOnly && ownPositionExists)
      return(false);

   return(true);
  }

//+------------------------------------------------------------------+
//| Check current spread                                             |
//+------------------------------------------------------------------+
bool IsSpreadAcceptable(const MqlTick &tick)
  {
   if(InpMaxSpreadPoints <= 0)
      return(true);

   double spreadPoints = (tick.ask - tick.bid) / _Point;

   if(spreadPoints > InpMaxSpreadPoints)
     {
      PrintFormat("Entry skipped: spread %.1f points exceeds configured maximum of %d points.",
                  spreadPoints,
                  InpMaxSpreadPoints);
      return(false);
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Manage all positions owned by this EA                            |
//+------------------------------------------------------------------+
void ManageOpenPositions(const MqlTick &tick)
  {
   for(int index = PositionsTotal() - 1; index >= 0; index--)
     {
      ulong ticket = PositionGetTicket(index);

      if(ticket == 0 || !PositionSelectByTicket(ticket))
         continue;

      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;

      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber)
         continue;

      ManageSinglePosition(ticket, tick);
     }
  }

//+------------------------------------------------------------------+
//| Manage trailing-stop logic for one selected position             |
//+------------------------------------------------------------------+
void ManageSinglePosition(const ulong ticket, const MqlTick &tick)
  {
   if(!PositionSelectByTicket(ticket))
      return;

   ENUM_POSITION_TYPE positionType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
   bool                isBuy       = (positionType == POSITION_TYPE_BUY);

   double openPrice   = PositionGetDouble(POSITION_PRICE_OPEN);
   double currentSL   = PositionGetDouble(POSITION_SL);
   double currentTP   = PositionGetDouble(POSITION_TP);
   double marketPrice = isBuy ? tick.bid : tick.ask;

   if(openPrice <= 0.0 || marketPrice <= 0.0)
      return;

   double profitPercent = 0.0;

   if(isBuy)
      profitPercent = ((marketPrice - openPrice) / openPrice) * 100.0;
   else
      profitPercent = ((openPrice - marketPrice) / openPrice) * 100.0;

   double candidateSL = GetClassicTrailingStop(isBuy, marketPrice, profitPercent);

   if(candidateSL <= 0.0)
      return;

   candidateSL = NormalizeDouble(candidateSL, _Digits);

   if(!CanModifyStop(isBuy, openPrice, marketPrice, currentSL, candidateSL))
      return;

   ResetLastError();

   bool requestSent = g_trade.PositionModify(ticket, candidateSL, currentTP);

   if(!requestSent || !IsTradeResultSuccessful())
     {
      PrintFormat("Position modification failed. Ticket=%I64u, Retcode=%u, Description=%s, Error=%d",
                  ticket,
                  g_trade.ResultRetcode(),
                  g_trade.ResultRetcodeDescription(),
                  GetLastError());
     }
  }

//+------------------------------------------------------------------+
//| Calculate percentage-based trailing stop                         |
//| (InpTrailingTriggerPercent = 0 disables trailing entirely)        |
//+------------------------------------------------------------------+
double GetClassicTrailingStop(const bool isBuy,
                              const double marketPrice,
                              const double profitPercent)
  {
   if(InpTrailingTriggerPercent <= 0.0 || InpTrailingDistancePercent <= 0.0)
      return(0.0);

   if(profitPercent < InpTrailingTriggerPercent)
      return(0.0);

   double distance = marketPrice * InpTrailingDistancePercent / 100.0;

   if(isBuy)
      return(marketPrice - distance);

   return(marketPrice + distance);
  }

//+------------------------------------------------------------------+
//| Validate whether a stop-loss modification is permissible         |
//+------------------------------------------------------------------+
bool CanModifyStop(const bool isBuy,
                   const double openPrice,
                   const double marketPrice,
                   const double currentSL,
                   const double candidateSL)
  {
   int stopsLevelPoints  = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int freezeLevelPoints = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);

   double requiredDistance     = MathMax(stopsLevelPoints, freezeLevelPoints) * _Point;
   double trailingStepDistance = openPrice * InpTrailingStepPercent / 100.0;

   if(isBuy)
     {
      if(candidateSL >= marketPrice)
         return(false);

      if((marketPrice - candidateSL) < requiredDistance)
         return(false);

      if(currentSL > 0.0)
        {
         if(candidateSL <= currentSL)
            return(false);

         if(InpTrailingStepPercent > 0.0 && (candidateSL - currentSL) < trailingStepDistance)
            return(false);
        }
     }
   else
     {
      if(candidateSL <= marketPrice)
         return(false);

      if((candidateSL - marketPrice) < requiredDistance)
         return(false);

      if(currentSL > 0.0)
        {
         if(candidateSL >= currentSL)
            return(false);

         if(InpTrailingStepPercent > 0.0 && (currentSL - candidateSL) < trailingStepDistance)
            return(false);
        }
     }

   return(true);
  }

//+------------------------------------------------------------------+
//| Build a short order comment                                      |
//+------------------------------------------------------------------+
string BuildTradeComment(const string direction)
  {
   return(StringFormat("MACX%s %d-%d", direction, InpFastMAPeriod, InpSlowMAPeriod));
  }

//+------------------------------------------------------------------+
//| Determine whether trade server accepted the request              |
//+------------------------------------------------------------------+
bool IsTradeResultSuccessful()
  {
   uint retcode = g_trade.ResultRetcode();

   return(retcode == TRADE_RETCODE_DONE ||
          retcode == TRADE_RETCODE_DONE_PARTIAL ||
          retcode == TRADE_RETCODE_PLACED);
  }

//+------------------------------------------------------------------+
//| Print a standardized trade failure message                       |
//+------------------------------------------------------------------+
void PrintTradeFailure(const string action)
  {
   PrintFormat("%s request failed. Retcode=%u, Description=%s, Error=%d",
               action,
               g_trade.ResultRetcode(),
               g_trade.ResultRetcodeDescription(),
               GetLastError());
  }
//+------------------------------------------------------------------+